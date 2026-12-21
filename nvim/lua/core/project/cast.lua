-- core/project/cast.lua
-- CAST locator: builds the project AST for a cast-managed project from its
-- sources -- project-info.md (the manifest) and each configuration's
-- compile_commands.json. Every value written into the AST traces to one
-- table row or one compile-database entry; nothing here reads generated
-- output (CMakeLists.txt, .clangd).
local M = {}

M.CAST_BINARY = vim.fn.has('win32') == 1 and 'cast.exe' or 'cast'
M.TOOLCHAIN_MANIFEST = 'cast/spell.md'

-- The project marker: presence of this file at a root is what makes that
-- root a cast-managed project (core/project.lua's getLocator reads it).
-- cast/spell.md above is a different file with a different job -- the
-- manifest the `cast` CLI itself builds from, which a framework root also
-- carries (for its own codegen) without being an nvim project.
M.MANIFEST = 'project-info.md'
local MANIFEST = M.MANIFEST
local COMPILE_DATABASE = 'compile_commands.json'
local TABLES_FLAG = '--tables'
local DEFAULT_ARGUMENT = 'default'
local DEBUGGER = 'whatdbg'
local PROFILE_MANIFEST = 'profile-info.md'

-- The manifest contract: every table and every ## cmake key the AST is
-- built from. A manifest missing any of them is not a project.
local REQUIRED_TABLES = { 'index', 'project info', 'cmake', 'toolchain' }
local REQUIRED_CMAKE_KEYS = { 'modulePath', 'targetName', 'productName', 'bundleIdentifier' }

-- The tables that declare framework modules: ## modules in a JUCE-free
-- manifest, ## user module in a JUCE-coupled one.
local MODULE_TABLES = { 'modules', 'user module' }

local is_windows = vim.fn.has('win32') == 1
local PLATFORM = is_windows and 'win' or 'mac'

-- Per-format artefact layout of each toolchain. A manifest with a jucePath
-- builds through JUCE's juce_add_* functions: {artefacts} is
-- <buildDir>/<targetName>_artefacts/<buildType> -- JUCE names the artefact
-- directory after the CMake target, which the manifest declares separately
-- from the product name it may not be a legal identifier for. A JUCE-free
-- manifest builds through the JAM blocks (jam/cast/jam.cast), which write
-- every product straight into <buildDir>. {name} is the PRODUCT_NAME.
-- A format without an entry for the host platform is not a target there.
local FORMAT_LAYOUT = {
  juce = {
    Standalone = { type = 'executable',
                   mac = '{artefacts}/Standalone/{name}.app/Contents/MacOS/{name}',
                   win = '{artefacts}/Standalone/{name}.exe' },
    VST3 = { type = 'plugin',
             mac = '{artefacts}/VST3/{name}.vst3/Contents/MacOS/{name}',
             win = '{artefacts}/VST3/{name}.vst3/Contents/x86_64-win/{name}.vst3' },
    AU = { type = 'plugin',
           mac = '{artefacts}/AU/{name}.component/Contents/MacOS/{name}' },
    AAX = { type = 'plugin',
            mac = '{artefacts}/AAX/{name}.aaxplugin/Contents/MacOS/{name}',
            win = '{artefacts}/AAX/{name}.aaxplugin/Contents/x64/{name}.aaxplugin' },
    VST = { type = 'plugin',
            mac = '{artefacts}/VST/{name}.vst/Contents/MacOS/{name}',
            win = '{artefacts}/VST/{name}.dll' },
    CLAP = { type = 'plugin',
             mac = '{buildDir}/{name}.clap/Contents/MacOS/{name}',
             win = '{buildDir}/{name}.clap' },
  },
  jam = {
    Standalone = { type = 'executable',
                   mac = '{buildDir}/{name}.app/Contents/MacOS/{name}',
                   win = '{buildDir}/{name}.exe' },
    VST3 = { type = 'plugin',
             mac = '{buildDir}/{name}.vst3/Contents/MacOS/{name}',
             win = '{buildDir}/{name}.vst3/Contents/x86_64-win/{name}.vst3' },
    AU = { type = 'plugin',
           mac = '{buildDir}/{name}.component/Contents/MacOS/{name}' },
    AAX = { type = 'plugin',
            mac = '{buildDir}/{name}.aaxplugin/Contents/MacOS/{name}',
            win = '{buildDir}/{name}.aaxplugin/Contents/x64/{name}.aaxplugin' },
    VST = { type = 'plugin',
            mac = '{buildDir}/{name}.vst/Contents/MacOS/{name}',
            win = '{buildDir}/{name}.dll' },
    CLAP = { type = 'plugin',
             mac = '{buildDir}/{name}.clap/Contents/MacOS/{name}',
             win = '{buildDir}/{name}.clap' },
  },
}

-- Non-plugin target-creation blocks produce exactly one artefact: JUCE's
-- ## cmake juceTargetFunction, or JAM's ## cmake targetType.
local APPLICATION_LAYOUT = {
  juce_add_console_app = { type = 'executable',
                           mac = '{artefacts}/{name}',
                           win = '{artefacts}/{name}.exe' },
  juce_add_gui_app = { type = 'executable',
                       mac = '{artefacts}/{name}.app/Contents/MacOS/{name}',
                       win = '{artefacts}/{name}.exe' },
  ['console-app'] = { type = 'executable',
                      mac = '{buildDir}/{name}',
                      win = '{buildDir}/{name}.exe' },
  ['gui-app'] = { type = 'executable',
                  mac = '{buildDir}/{name}.app/Contents/MacOS/{name}',
                  win = '{buildDir}/{name}.exe' },
}

local EXECUTABLE_LAYOUT = {
  type = 'executable',
  mac = '{buildDir}/{name}',
  win = '{buildDir}/{name}.exe',
}

local CAPABILITIES = {
  executable = { run = true, debug = true },
  plugin = { run = false, debug = true },
}

-- Plugins attach to a running host on macOS; on Windows the debugger
-- launches the host itself so every DLL load is tracked from birth.
local LAUNCH = {
  executable = { adapter = DEBUGGER, request = 'launch' },
  plugin = { adapter = DEBUGGER, request = is_windows and 'launch' or 'attach' },
}

-- Token count consumed by compile-command flags that never reach .clangd.
-- --target is dropped because LLVM triple parsing is case-sensitive and
-- CMake's Windows toolchain emits AMD64-pc-windows-msvc; clangd infers the
-- native triple from the compiler binary itself.
local FLAG_SKIP = { ['-o'] = 2, ['-c'] = 1, ['-target'] = 2 }

-- CMake's precompiled-header artefacts: the pch source entry in the compile
-- database (cmake_pch_*.hxx.cxx) and the force-include on real sources
-- (cmake_pch_*.hxx). Neither belongs in .clangd: the pch entry compiles a
-- header, and JuceHeader.h reaches clangd through -include instead.
local PCH_SOURCE = 'cmake_pch'

-- A two-column table as key -> value.
local function getValuesByKey(parsedTable, keyHeader, valueHeader)
  local values = {}
  for _, row in ipairs(parsedTable.rows) do
    values[row[keyHeader]] = row[valueHeader]
  end
  return values
end

local function getRows(byHeading, heading)
  local parsedTable = byHeading[heading]
  return parsedTable and parsedTable.rows or {}
end

local function getColumn(rows, column)
  local values = {}
  for _, row in ipairs(rows) do values[#values + 1] = row[column] end
  return values
end

-- A manifest path value as an absolute path: every ${VARIABLE} /
-- $ENV{NAME} reference expanded.
local function getPath(value, variables)
  local text = value:gsub('%$ENV{([%w_]+)}', function(name) return os.getenv(name) or '' end)
  text = text:gsub('%${([%w_]+)}', function(name) return variables[name] or '' end)
  return vim.fn.simplify(text)
end

local function render(layout, values)
  return (layout:gsub('{(%w+)}', values))
end

local function getConfiguration(root, record)
  local buildDirectory = record.command == 'cmake' and record.flag:match('%-B%s+(%S+)')
  if buildDirectory then
    return {
      buildType = record.flag:match('CMAKE_BUILD_TYPE=(%S+)'),
      buildDir = vim.fn.simplify(vim.fn.isabsolutepath(buildDirectory) == 1 and buildDirectory or root .. '/' .. buildDirectory),
    }
  end
  return nil
end

local function getConfigurations(root, toolchain)
  local configurations = {}
  for _, record in ipairs(toolchain.rows) do
    local configuration = getConfiguration(root, record)
    if configuration then
      local key = record.argument == '' and DEFAULT_ARGUMENT or record.argument
      configuration.argument = record.argument
      configurations[key] = configuration
    end
  end
  return configurations
end

-- The profile lanes: the ## toolchain table of profile-info.md, keyed by
-- argument like the manifest's own lanes. Its rows run at the project root.
local function getProfileConfigurations(root, profileFiles)
  local configurations = {}
  for _, file in ipairs(profileFiles) do
    for _, parsedTable in ipairs(file.tables) do
      if parsedTable.name:lower() == 'toolchain' then configurations = getConfigurations(root, parsedTable) end
    end
  end
  return configurations
end

local function getLayouts(cmake, formats)
  if formats then
    local formatLayout = FORMAT_LAYOUT[cmake.jucePath and 'juce' or 'jam']
    local layouts = {}
    for _, format in ipairs(getColumn(formats.rows, 'value')) do
      layouts[#layouts + 1] = { name = format, layout = formatLayout[format] }
    end
    return layouts
  end
  local layout = APPLICATION_LAYOUT[cmake.juceTargetFunction or cmake.targetType] or EXECUTABLE_LAYOUT
  return { { name = cmake.productName, layout = layout } }
end

local function getProduct(layout, configurations, targetName, productName)
  local product = {}
  for key, configuration in pairs(configurations) do
    product[key] = render(layout, {
      artefacts = configuration.buildDir .. '/' .. targetName .. '_artefacts/' .. configuration.buildType,
      buildDir = configuration.buildDir,
      name = productName,
    })
  end
  return product
end

local function getTargets(cmake, formats, configurations)
  local targets = {}
  for _, entry in ipairs(getLayouts(cmake, formats)) do
    local layout = entry.layout and entry.layout[PLATFORM]
    if layout then
      targets[#targets + 1] = {
        name = entry.name,
        type = entry.layout.type,
        capabilities = vim.deepcopy(CAPABILITIES[entry.layout.type]),
        product = getProduct(layout, configurations, cmake.targetName, cmake.productName),
      }
    end
  end
  return targets
end

local function getLaunch(targets)
  local launch = {}
  for _, target in ipairs(targets) do
    launch[target.name] = vim.deepcopy(LAUNCH[target.type])
  end
  return launch
end

-- Each module row names its own root: the module lives at <root>/<name>.
local function getUserModules(byHeading, variables)
  local modules = {}
  for _, heading in ipairs(MODULE_TABLES) do
    for _, record in ipairs(getRows(byHeading, heading)) do
      modules[#modules + 1] = { name = record.name, root = getPath(record.root, variables) .. '/' .. record.name }
    end
  end
  return modules
end

-- Extracts every distinct compiler flag from one representative
-- compile-database entry, in command order. Two-token flags (-arch arm64)
-- stay two consecutive entries. Both CDB spellings are read: the
-- `arguments` array, or the single `command` string.
local function getFlags(entry)
  local tokens = entry.arguments or vim.split(entry.command, '%s+', { trimempty = true })
  local flags, seen = {}, {}
  local index = 2
  while index <= #tokens do
    local token, following = tokens[index], tokens[index + 1]
    local isPchArgument = following ~= nil and following:find(PCH_SOURCE, 1, true) ~= nil
    local skip = FLAG_SKIP[token] or (token:find('^%-%-target=') and 1) or (token == entry.file and 1)
      or (isPchArgument and (token:find('^%-Xarch_') or token == '-include') and 2)
      or (token:find(PCH_SOURCE, 1, true) and 1)
    if skip then
      index = index + skip
    elseif token:sub(1, 1) == '-' then
      local hasArgument = following ~= nil and (token == '-Xclang' or following:sub(1, 1) ~= '-')
        and not token:find('=', 1, true) and following ~= entry.file
      local key = hasArgument and (token .. ' ' .. following) or token
      if not seen[key] then
        seen[key] = true
        flags[#flags + 1] = token
        if hasArgument then flags[#flags + 1] = following end
      end
      index = index + (hasArgument and 2 or 1)
    else
      index = index + 1
    end
  end
  return flags
end

local function getCompile(configurations)
  local compile = {}
  for key, configuration in pairs(configurations) do
    local database = configuration.buildDir .. '/' .. COMPILE_DATABASE
    if vim.fn.filereadable(database) == 1 then
      local entries = vim.json.decode(table.concat(vim.fn.readfile(database), '\n'))
      local sourceEntry
      for _, candidate in ipairs(entries) do
        if not candidate.file:find(PCH_SOURCE, 1, true) then
          sourceEntry = candidate
          break
        end
      end
      assert(sourceEntry, 'cast: no source entry in compile database ' .. database)
      local flags = getFlags(sourceEntry)
      compile[key] = {
        database = database,
        flags = flags,
      }
    end
  end
  return compile
end

-- Every file the AST was built from, once each: the manifest, the profile
-- manifest, and each distinct compile database -- the configurations'
-- first, then the profile lanes' (configurations may share a build
-- directory).
local function getSources(manifest, configurations, profileManifests, profileConfigurations)
  local sources, seen = { manifest }, { [manifest] = true }
  for _, path in ipairs(profileManifests) do
    if not seen[path] then
      seen[path] = true
      sources[#sources + 1] = path
    end
  end
  for _, declared in ipairs({ configurations, profileConfigurations }) do
    local keys = vim.tbl_keys(declared)
    table.sort(keys)
    for _, key in ipairs(keys) do
      local database = declared[key].buildDir .. '/' .. COMPILE_DATABASE
      if not seen[database] then
        seen[database] = true
        sources[#sources + 1] = database
      end
    end
  end
  return sources
end

local function getFiles(paths)
  local result = vim.system(vim.list_extend({ M.CAST_BINARY, TABLES_FLAG }, paths), { text = true }):wait()
  if result.code == 0 then return vim.json.decode(result.stdout) end
  return nil, vim.trim(result.stderr)
end

local function getTablesByHeading(file)
  local byHeading = {}
  for _, parsedTable in ipairs(file.tables) do byHeading[parsedTable.name:lower()] = parsedTable end
  for _, heading in ipairs(REQUIRED_TABLES) do
    if not byHeading[heading] then return nil, MANIFEST .. ' has no ## ' .. heading .. ' table' end
  end
  return byHeading
end

local function getCmake(byHeading)
  local cmake = getValuesByKey(byHeading['cmake'], 'key', 'value')
  for _, key in ipairs(REQUIRED_CMAKE_KEYS) do
    if not cmake[key] then return nil, MANIFEST .. ' ## cmake has no ' .. key .. ' row' end
  end
  return cmake
end

-- The CMake variables the manifest's own values reference, in dependency
-- order: the two roots first, since every other path is written in their
-- terms.
local function getVariables(root, cmake)
  local variables = { CMAKE_CURRENT_SOURCE_DIR = root }
  variables.CAST_JUCE_PATH = cmake.jucePath and getPath(cmake.jucePath, variables) or nil
  variables.CAST_MODULE_PATH = getPath(cmake.modulePath, variables)
  return variables
end

function M.build(root, selection)
  local manifest = root .. '/' .. MANIFEST
  local profileManifest = root .. '/' .. PROFILE_MANIFEST
  local profileManifests = vim.fn.filereadable(profileManifest) == 1 and { profileManifest } or {}
  local files, failure = getFiles(vim.list_extend({ manifest }, profileManifests))
  if not files then return nil, failure end
  local byHeading, tablesFailure = getTablesByHeading(table.remove(files, 1))
  if not byHeading then return nil, tablesFailure end
  local cmake, cmakeFailure = getCmake(byHeading)
  if not cmake then return nil, cmakeFailure end

  local info = getValuesByKey(byHeading['project info'], 'name', 'value')
  local variables = getVariables(root, cmake)

  local configurations = getConfigurations(root, byHeading['toolchain'])
  local targets = getTargets(cmake, byHeading['plugin format'], configurations)
  local compile = getCompile(configurations)
  local profileConfigurations = getProfileConfigurations(root, files)
  local profileCompile = getCompile(profileConfigurations)

  return {
    sources = getSources(manifest, configurations, profileManifests, profileConfigurations),
    manifest = { root = root, name = info.projectName, version = info.versionString, id = cmake.bundleIdentifier },
    toolchain = { name = 'cast', manifest = M.TOOLCHAIN_MANIFEST },
    dependencies = {
      juce = cmake.jucePath and { root = variables.CAST_JUCE_PATH, modules = getColumn(getRows(byHeading, 'juce module'), 'value') } or nil,
      user = { root = variables.CAST_MODULE_PATH, modules = getUserModules(byHeading, variables) },
    },
    configurations = configurations,
    targets = targets,
    launch = getLaunch(targets),
    compile = compile,
    profileCompile = profileCompile,
    selection = selection,
  }
end

return M
