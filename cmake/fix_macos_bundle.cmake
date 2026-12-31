# Post-install fix-up for the macOS application bundle.
#
# The build tree's POST_BUILD MuPDF snapshot contains the MuPDF dependency
# closure, while CMake's RUNTIME_DEPENDENCY_SET supplies the remaining
# dependencies (Qt frameworks, Exiv2, etc.).  Those additions happen after the
# build notarization/signing step and leave absolute Homebrew load commands in
# the installed bundle.  This script:
#
#   1. Resolves the remaining non-MuPDF runtime dependencies, excluding only
#      libraries that are actually reachable from the bundled libmupdf.dylib.
#   2. Rewrites every non-system dependency and install name to @rpath.
#   3. Adds an @loader_path-relative Framework rpath and removes absolute
#      rpaths from every Mach-O file in the bundle.
#   4. Signs every Mach-O file and framework, then signs and verifies the .app.
#
# Run at install time via install(SCRIPT ...).

set(_install_prefix "$ENV{DESTDIR}${CMAKE_INSTALL_PREFIX}")
if(NOT _install_prefix STREQUAL "")
    string(REGEX REPLACE "/+$" "" _install_prefix "${_install_prefix}")
endif()
if(_install_prefix STREQUAL "")
    set(_install_prefix "/")
endif()

set(_app_bundle "${_install_prefix}/scantailor-deviant.app")
set(_contents_dir "${_app_bundle}/Contents")
set(_frameworks_dir "${_contents_dir}/Frameworks")
set(_app_executable "${_contents_dir}/MacOS/scantailor-deviant")

if(NOT IS_DIRECTORY "${_app_bundle}")
    message(FATAL_ERROR "fix_macos_bundle: installed app bundle not found: ${_app_bundle}")
endif()
if(NOT EXISTS "${_app_executable}")
    message(FATAL_ERROR "fix_macos_bundle: installed executable not found: ${_app_executable}")
endif()
file(MAKE_DIRECTORY "${_frameworks_dir}")

# ---------------------------------------------------------------------------
# Mach-O inspection helpers
# ---------------------------------------------------------------------------

function(macho_dependencies _lib _out_var)
    execute_process(
        COMMAND /usr/bin/otool -D "${_lib}"
        OUTPUT_VARIABLE _id_out
        OUTPUT_STRIP_TRAILING_WHITESPACE
        ERROR_QUIET)
    set(_self_id "")
    string(REPLACE "\n" ";" _id_lines "${_id_out}")
    list(LENGTH _id_lines _id_count)
    if(_id_count GREATER 1)
        list(GET _id_lines 1 _self_id)
        string(STRIP "${_self_id}" _self_id)
    endif()

    execute_process(
        COMMAND /usr/bin/otool -L "${_lib}"
        OUTPUT_VARIABLE _out
        OUTPUT_STRIP_TRAILING_WHITESPACE
        ERROR_QUIET
        RESULT_VARIABLE _res)
    if(NOT _res EQUAL 0)
        set(${_out_var} "" PARENT_SCOPE)
        return()
    endif()
    string(REPLACE "\n" ";" _lines "${_out}")
    list(LENGTH _lines _count)
    if(_count LESS 1)
        set(${_out_var} "" PARENT_SCOPE)
        return()
    endif()
    # The first line is the path being inspected, not a load command.
    list(REMOVE_AT _lines 0)
    set(_deps "")
    foreach(_line IN LISTS _lines)
        if(_line MATCHES "^[ \t]+([^ \t(]+)")
            set(_dep "${CMAKE_MATCH_1}")
            # For dylibs otool -L also reports LC_ID_DYLIB as its first entry.
            if(NOT _dep STREQUAL _self_id)
                list(APPEND _deps "${_dep}")
            endif()
        endif()
    endforeach()
    set(${_out_var} "${_deps}" PARENT_SCOPE)
endfunction()

function(macho_id _lib _out_var)
    execute_process(
        COMMAND /usr/bin/otool -D "${_lib}"
        OUTPUT_VARIABLE _out
        OUTPUT_STRIP_TRAILING_WHITESPACE
        ERROR_QUIET
        RESULT_VARIABLE _res)
    if(NOT _res EQUAL 0)
        set(${_out_var} "" PARENT_SCOPE)
        return()
    endif()
    string(REPLACE "\n" ";" _lines "${_out}")
    list(LENGTH _lines _count)
    if(_count LESS 2)
        set(${_out_var} "" PARENT_SCOPE)
        return()
    endif()
    list(GET _lines 1 _id)
    string(STRIP "${_id}" _id)
    set(${_out_var} "${_id}" PARENT_SCOPE)
endfunction()

function(macho_rpaths _lib _out_var)
    execute_process(
        COMMAND /usr/bin/otool -l "${_lib}"
        OUTPUT_VARIABLE _out
        ERROR_QUIET
        RESULT_VARIABLE _res)
    if(NOT _res EQUAL 0)
        set(${_out_var} "" PARENT_SCOPE)
        return()
    endif()
    string(REPLACE "\n" ";" _lines "${_out}")
    set(_rpaths "")
    set(_want_path FALSE)
    foreach(_line IN LISTS _lines)
        if(_line MATCHES "cmd LC_RPATH")
            set(_want_path TRUE)
        elseif(_want_path AND _line MATCHES "path ([^ ]+)")
            list(APPEND _rpaths "${CMAKE_MATCH_1}")
            set(_want_path FALSE)
        endif()
    endforeach()
    set(${_out_var} "${_rpaths}" PARENT_SCOPE)
endfunction()

# ---------------------------------------------------------------------------
# 1. Find the exact MuPDF closure already present in the bundle and install
#    the remaining runtime dependencies.
# ---------------------------------------------------------------------------

set(_mupdf_closure "libmupdf.dylib")
set(_closure_queue "libmupdf.dylib")
while(_closure_queue)
    list(POP_FRONT _closure_queue _current)
    set(_current_lib "${_frameworks_dir}/${_current}")
    if(NOT EXISTS "${_current_lib}")
        continue()
    endif()
    macho_dependencies("${_current_lib}" _deps)
    foreach(_dep IN LISTS _deps)
        if(_dep MATCHES "^/usr/lib/|^/System/|^/Library/")
            continue()
        endif()
        get_filename_component(_dep_name "${_dep}" NAME)
        if(EXISTS "${_frameworks_dir}/${_dep_name}"
                AND NOT _dep_name IN_LIST _mupdf_closure)
            list(APPEND _mupdf_closure "${_dep_name}")
            list(APPEND _closure_queue "${_dep_name}")
        endif()
    endforeach()
endwhile()

set(_exclude_regexes "")
foreach(_name IN LISTS _mupdf_closure)
    string(REPLACE "." "\\." _escaped "${_name}")
    string(REPLACE "+" "\\+" _escaped "${_escaped}")
    list(APPEND _exclude_regexes "${_escaped}$")
endforeach()

set(_runtime_executables "${_app_executable}")
set(_cli_executable "${_contents_dir}/Library/scantailor-deviant-cli")
if(EXISTS "${_cli_executable}")
    list(APPEND _runtime_executables "${_cli_executable}")
endif()

set(_plugin_modules "")
file(GLOB_RECURSE _plugin_candidates LIST_DIRECTORIES false
    "${_contents_dir}/PlugIns/*")
foreach(_plugin IN LISTS _plugin_candidates)
    if(IS_DIRECTORY "${_plugin}")
        continue()
    endif()
    file(READ_SYMLINK "${_plugin}" _plugin_link RESULT _plugin_link_res)
    if(_plugin_link_res EQUAL 0)
        continue()
    endif()
    file(SIZE "${_plugin}" _plugin_size)
    if(_plugin_size LESS 4)
        continue()
    endif()
    file(READ "${_plugin}" _plugin_magic LIMIT 4 HEX)
    if(_plugin_magic MATCHES "^(cffaedfe|cefaedfe|feedface|feedfacf|cafebabe|bebafeca|cafebabf|bfbafeca)$")
        list(APPEND _plugin_modules "${_plugin}")
    endif()
endforeach()

# @rpath references are resolved by dyld using the LC_RPATH entries of the
# referencing image. Conda-forge's relocatable build rewrites rpaths to point
# relative to the package prefix (or @loader_path/module locations). Add the
# known dependency library directories as temporary absolute rpaths so CMake's
# dependency resolver can find those libraries; step 3 removes all absolute
# rpaths again after rewriting the load commands.
if(DEFINED SCANTAILOR_MACOS_DEP_SEARCH_DIRS)
    foreach(_search_dir IN LISTS SCANTAILOR_MACOS_DEP_SEARCH_DIRS)
        if(NOT IS_DIRECTORY "${_search_dir}")
            continue()
        endif()
        foreach(_target IN LISTS _runtime_executables _plugin_modules)
            execute_process(COMMAND /bin/chmod u+w "${_target}" ERROR_QUIET)
            macho_rpaths("${_target}" _existing_rpaths)
            if(_search_dir IN_LIST _existing_rpaths)
                continue()
            endif()
            execute_process(
                COMMAND /usr/bin/install_name_tool -add_rpath "${_search_dir}" "${_target}"
                RESULT_VARIABLE _res
                ERROR_QUIET)
            if(NOT _res EQUAL 0)
                message(FATAL_ERROR
                    "fix_macos_bundle: install_name_tool -add_rpath failed in ${_target}: ${_search_dir}")
            endif()
        endforeach()
    endforeach()
endif()

file(GET_RUNTIME_DEPENDENCIES
    RESOLVED_DEPENDENCIES_VAR _runtime_deps
    EXECUTABLES ${_runtime_executables}
    MODULES ${_plugin_modules}
    BUNDLE_EXECUTABLE "${_app_executable}"
    PRE_EXCLUDE_REGEXES "^/System" "^/Library" "^/usr/lib"
    POST_EXCLUDE_REGEXES ${_exclude_regexes}
)

set(_installed_frameworks "")
foreach(_dep IN LISTS _runtime_deps)
    if(_dep MATCHES "\\.framework/")
        string(REGEX REPLACE "(.*\\.framework)/.*" "\\1" _framework_path "${_dep}")
        get_filename_component(_framework_name "${_framework_path}" NAME)
        if(NOT _framework_name IN_LIST _installed_frameworks)
            file(INSTALL DESTINATION "${_frameworks_dir}"
                    TYPE DIRECTORY FILES "${_framework_path}"
                    USE_SOURCE_PERMISSIONS)
            list(APPEND _installed_frameworks "${_framework_name}")
        endif()
    else()
        file(INSTALL DESTINATION "${_frameworks_dir}"
                TYPE SHARED_LIBRARY FILES "${_dep}"
                FOLLOW_SYMLINK_CHAIN)
    endif()
endforeach()

# ---------------------------------------------------------------------------
# 2. Collect every Mach-O file in the installed bundle.
# ---------------------------------------------------------------------------

file(GLOB_RECURSE _candidate_files LIST_DIRECTORIES false "${_app_bundle}/*")
set(_macho_files "")
set(_seen_realpaths "")
foreach(_candidate IN LISTS _candidate_files)
    if(IS_DIRECTORY "${_candidate}")
        continue()
    endif()
    file(READ_SYMLINK "${_candidate}" _link_target RESULT _link_res)
    if(_link_res EQUAL 0)
        continue()
    endif()
    file(SIZE "${_candidate}" _candidate_size)
    if(_candidate_size LESS 4)
        continue()
    endif()
    file(READ "${_candidate}" _magic LIMIT 4 HEX)
    if(NOT _magic MATCHES "^(cffaedfe|cefaedfe|feedface|feedfacf|cafebabe|bebafeca|cafebabf|bfbafeca)$")
        continue()
    endif()
    get_filename_component(_real "${_candidate}" REALPATH)
    if(_real IN_LIST _seen_realpaths)
        continue()
    endif()
    list(APPEND _seen_realpaths "${_real}")
    list(APPEND _macho_files "${_real}")
endforeach()

# ---------------------------------------------------------------------------
# 3. Rewrite load commands, install names, and rpaths.
# ---------------------------------------------------------------------------

set(_framework_roots "")
foreach(_file IN LISTS _macho_files)
    execute_process(COMMAND /bin/chmod u+w "${_file}" ERROR_QUIET)

    macho_dependencies("${_file}" _deps)
    foreach(_dep IN LISTS _deps)
        if(_dep MATCHES "^/usr/lib/|^/System/|^/Library/")
            continue()
        endif()
        if(_dep MATCHES "^@rpath/|^@executable_path/|^@loader_path/")
            continue()
        endif()

        set(_new_ref "")
        if(_dep MATCHES "\\.framework/")
            if(_dep MATCHES "([^/]+\\.framework/.*)$")
                set(_framework_rel "${CMAKE_MATCH_1}")
                if(EXISTS "${_frameworks_dir}/${_framework_rel}")
                    set(_new_ref "@rpath/${_framework_rel}")
                endif()
            endif()
        else()
            get_filename_component(_dep_name "${_dep}" NAME)
            if(EXISTS "${_frameworks_dir}/${_dep_name}")
                set(_new_ref "@rpath/${_dep_name}")
            endif()
        endif()

        if(_new_ref STREQUAL "")
            message(FATAL_ERROR
                "fix_macos_bundle: unresolved dependency in ${_file}: ${_dep}")
        endif()
        if(NOT _new_ref STREQUAL _dep)
            execute_process(
                COMMAND /usr/bin/install_name_tool -change "${_dep}" "${_new_ref}" "${_file}"
                RESULT_VARIABLE _res
                ERROR_QUIET)
            if(NOT _res EQUAL 0)
                message(FATAL_ERROR
                    "fix_macos_bundle: install_name_tool -change failed in ${_file}: ${_dep}")
            endif()
        endif()
    endforeach()

    macho_id("${_file}" _id)
    if(_id MATCHES "^/" AND NOT _id MATCHES "^/usr/lib/|^/System/|^/Library/")
        set(_new_id "")
        if(_id MATCHES "([^/]+\\.framework/.*)$")
            set(_new_id "@rpath/${CMAKE_MATCH_1}")
        else()
            get_filename_component(_id_name "${_id}" NAME)
            set(_new_id "@rpath/${_id_name}")
        endif()
        execute_process(
            COMMAND /usr/bin/install_name_tool -id "${_new_id}" "${_file}"
            RESULT_VARIABLE _res
            ERROR_QUIET)
        if(NOT _res EQUAL 0)
            message(FATAL_ERROR
                "fix_macos_bundle: install_name_tool -id failed in ${_file}")
        endif()
    endif()

    macho_rpaths("${_file}" _rpaths)
    set(_kept_rpaths "")
    foreach(_rpath IN LISTS _rpaths)
        if(_rpath MATCHES "^/")
            execute_process(
                COMMAND /usr/bin/install_name_tool -delete_rpath "${_rpath}" "${_file}"
                RESULT_VARIABLE _res
                ERROR_QUIET)
            if(NOT _res EQUAL 0)
                message(FATAL_ERROR
                    "fix_macos_bundle: install_name_tool -delete_rpath failed in ${_file}: ${_rpath}")
            endif()
        else()
            list(APPEND _kept_rpaths "${_rpath}")
        endif()
    endforeach()

    get_filename_component(_file_dir "${_file}" DIRECTORY)
    file(RELATIVE_PATH _rel_frameworks "${_file_dir}" "${_frameworks_dir}")
    if(_rel_frameworks STREQUAL "" OR _rel_frameworks STREQUAL ".")
        set(_needed_rpath "@loader_path")
    else()
        set(_needed_rpath "@loader_path/${_rel_frameworks}")
    endif()
    if(NOT _needed_rpath IN_LIST _kept_rpaths)
        execute_process(
            COMMAND /usr/bin/install_name_tool -add_rpath "${_needed_rpath}" "${_file}"
            RESULT_VARIABLE _res
            ERROR_QUIET)
        if(NOT _res EQUAL 0)
            message(FATAL_ERROR
                "fix_macos_bundle: install_name_tool -add_rpath failed in ${_file}: ${_needed_rpath}")
        endif()
    endif()

    string(FIND "${_file}" ".framework/" _framework_pos)
    if(NOT _framework_pos EQUAL -1)
        math(EXPR _framework_end "${_framework_pos} + 10")
        string(SUBSTRING "${_file}" 0 ${_framework_end} _framework_root)
        if(NOT _framework_root IN_LIST _framework_roots)
            list(APPEND _framework_roots "${_framework_root}")
        endif()
    endif()
endforeach()

# ---------------------------------------------------------------------------
# 4. Sign all nested code first, then the application bundle itself.
# ---------------------------------------------------------------------------

get_filename_component(_app_executable_real "${_app_executable}" REALPATH)
foreach(_file IN LISTS _macho_files)
    # The main executable is signed as part of the enclosing app bundle below.
    if(_file STREQUAL _app_executable_real)
        continue()
    endif()
    string(FIND "${_file}" ".framework/" _framework_pos)
    if(NOT _framework_pos EQUAL -1)
        continue()
    endif()
    execute_process(COMMAND /usr/bin/xattr -cr "${_file}" ERROR_QUIET)
    execute_process(
        COMMAND /usr/bin/codesign --force --sign - "${_file}"
        RESULT_VARIABLE _res
        ERROR_VARIABLE _err)
    if(NOT _res EQUAL 0)
        message(FATAL_ERROR "fix_macos_bundle: codesign failed for ${_file}: ${_err}")
    endif()
endforeach()

foreach(_framework_root IN LISTS _framework_roots)
    execute_process(COMMAND /bin/chmod -R u+w "${_framework_root}" ERROR_QUIET)
    execute_process(COMMAND /usr/bin/xattr -cr "${_framework_root}" ERROR_QUIET)
    execute_process(
        COMMAND /usr/bin/codesign --force --sign - "${_framework_root}"
        RESULT_VARIABLE _res
        ERROR_VARIABLE _err)
    if(NOT _res EQUAL 0)
        message(FATAL_ERROR
            "fix_macos_bundle: codesign failed for ${_framework_root}: ${_err}")
    endif()
endforeach()

execute_process(COMMAND /bin/chmod -R u+w "${_app_bundle}" ERROR_QUIET)
execute_process(COMMAND /usr/bin/xattr -cr "${_app_bundle}" ERROR_QUIET)
execute_process(
    COMMAND /usr/bin/codesign --force --sign - "${_app_bundle}"
    RESULT_VARIABLE _res
    ERROR_VARIABLE _err)
if(NOT _res EQUAL 0)
    message(FATAL_ERROR "fix_macos_bundle: codesign failed for ${_app_bundle}: ${_err}")
endif()

# ---------------------------------------------------------------------------
# 5. Verify the bundle and ensure no external absolute load paths remain.
# ---------------------------------------------------------------------------

execute_process(
    COMMAND /usr/bin/codesign --verify --deep --strict --verbose=2 "${_app_bundle}"
    RESULT_VARIABLE _verify_res
    OUTPUT_VARIABLE _verify_out
    ERROR_VARIABLE _verify_err)
if(NOT _verify_res EQUAL 0)
    message(FATAL_ERROR
        "fix_macos_bundle: codesign verification failed for ${_app_bundle}: "
        "${_verify_out}${_verify_err}")
endif()

foreach(_file IN LISTS _macho_files)
    macho_dependencies("${_file}" _deps)
    foreach(_dep IN LISTS _deps)
        if(_dep MATCHES "^/"
                AND NOT _dep MATCHES "^/usr/lib/|^/System/|^/Library/")
            message(FATAL_ERROR
                "fix_macos_bundle: absolute dependency remains in ${_file}: ${_dep}")
        endif()
    endforeach()
    macho_id("${_file}" _id)
    if(_id MATCHES "^/"
            AND NOT _id MATCHES "^/usr/lib/|^/System/|^/Library/")
        message(FATAL_ERROR
            "fix_macos_bundle: absolute install name remains in ${_file}: ${_id}")
    endif()
    macho_rpaths("${_file}" _rpaths)
    foreach(_rpath IN LISTS _rpaths)
        if(_rpath MATCHES "^/")
            message(FATAL_ERROR
                "fix_macos_bundle: absolute rpath remains in ${_file}: ${_rpath}")
        endif()
    endforeach()
endforeach()

message(STATUS "fix_macos_bundle: installed bundle fixed up and signed: ${_app_bundle}")
