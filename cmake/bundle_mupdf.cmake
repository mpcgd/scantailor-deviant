# Bundle the MuPDF shared library and its non-system dependencies alongside
# the executables.
#
# Why: Homebrew's libmupdf.dylib reports compatibility version 0.0.0, so the
# dynamic loader will happily load a *new*, ABI-incompatible MuPDF into a
# previously built binary after `brew upgrade mupdf`. PDF loading then
# silently breaks until the project is rebuilt. Snapshotting the exact dylib
# that was linked against makes the binary immune to brew upgrades.
#
# Worse, libmupdf.dylib records *absolute* load paths for its own
# dependencies (libgumbo.3.dylib, libharfbuzz.0.dylib, ...). When Homebrew
# upgrades one of these packages the versioned library file is renamed
# (libgumbo.3.dylib -> libgumbo.4.dylib) and dyld aborts at launch with
# "Library not loaded: /opt/homebrew/.../libgumbo.3.dylib".
#
# This script therefore snapshots not just libmupdf.dylib but the whole
# closure of its non-system dependencies: every dependency is copied into the
# same directory as the snapshot, given a stable @rpath-relative install
# name, and every load command referencing an absolute Homebrew path is
# rewritten to @rpath/<basename>. All @rpath entries of the executables point
# at that directory, so the app becomes self-contained and immune to any
# future `brew upgrade` of mupdf or its dependencies.
#
# Usage (run via `cmake -P` from a POST_BUILD step):
#   cmake -DSRC_LIB=<path to libmupdf.dylib> \
#         -DDEST_LIB=<where to place the bundled copy> \
#         -DBIN=<the executable just linked> \
#         -P bundle_mupdf.cmake
#
# The script is idempotent: re-running it only touches files whose source
# library or load commands actually changed.  Source hashes are tracked in a
# sidecar stamp file outside the app bundle (rewritten copies differ from
# their originals because of install_name_tool and codesign).

if(NOT EXISTS "${SRC_LIB}")
    message(FATAL_ERROR "bundle_mupdf: MuPDF library not found: ${SRC_LIB}")
endif()

get_filename_component(SRC_LIB "${SRC_LIB}" REALPATH)
get_filename_component(SRC_LIB_DIR "${SRC_LIB}" DIRECTORY)
get_filename_component(BIN "${BIN}" REALPATH)
get_filename_component(DEST_LIB "${DEST_LIB}" REALPATH)
get_filename_component(DEST_DIR "${DEST_LIB}" DIRECTORY)
file(MAKE_DIRECTORY "${DEST_DIR}")

# Keep the source-hash stamp outside the .app bundle so it does not become
# part of the sealed bundle resources (and is not installed with the app).
set(STAMP_FILE "${DEST_DIR}/.bundle_mupdf_sources")
string(FIND "${DEST_LIB}" ".app/Contents/" _app_contents_pos)
if(NOT _app_contents_pos EQUAL -1)
    string(SUBSTRING "${DEST_LIB}" 0 ${_app_contents_pos} _app_base)
    get_filename_component(_app_parent "${_app_base}" DIRECTORY)
    get_filename_component(_app_name "${_app_base}" NAME)
    set(STAMP_FILE "${_app_parent}/.${_app_name}_bundle_mupdf_sources")
endif()

set_property(GLOBAL PROPERTY BUNDLE_MUPDF_SOURCE_HASHES "")
if(EXISTS "${STAMP_FILE}")
    file(STRINGS "${STAMP_FILE}" _stamp_lines)
    foreach(_line IN LISTS _stamp_lines)
        string(FIND "${_line}" "|" _sep)
        if(_sep GREATER 0)
            string(SUBSTRING "${_line}" 0 ${_sep} _stamp_name)
            math(EXPR _hash_start "${_sep} + 1")
            string(SUBSTRING "${_line}" ${_hash_start} -1 _stamp_hash)
            set_property(GLOBAL APPEND PROPERTY BUNDLE_MUPDF_SOURCE_HASHES
                "${_stamp_name}|${_stamp_hash}")
        endif()
    endforeach()
endif()

function(stamp_hash_get _base _out_var)
    get_property(_entries GLOBAL PROPERTY BUNDLE_MUPDF_SOURCE_HASHES)
    set(_result "")
    foreach(_entry IN LISTS _entries)
        string(REPLACE "|" ";" _parts "${_entry}")
        list(GET _parts 0 _entry_name)
        list(GET _parts 1 _entry_hash)
        if(_entry_name STREQUAL _base)
            set(_result "${_entry_hash}")
        endif()
    endforeach()
    set(${_out_var} "${_result}" PARENT_SCOPE)
endfunction()

function(stamp_hash_set _base _hash)
    get_property(_entries GLOBAL PROPERTY BUNDLE_MUPDF_SOURCE_HASHES)
    set(_new_entries "")
    set(_updated FALSE)
    foreach(_entry IN LISTS _entries)
        string(REPLACE "|" ";" _parts "${_entry}")
        list(GET _parts 0 _entry_name)
        if(_entry_name STREQUAL _base)
            if(NOT _hash STREQUAL "")
                list(APPEND _new_entries "${_base}|${_hash}")
            endif()
            set(_updated TRUE)
        else()
            list(APPEND _new_entries "${_entry}")
        endif()
    endforeach()
    if(NOT _updated AND NOT _hash STREQUAL "")
        list(APPEND _new_entries "${_base}|${_hash}")
    endif()
    set_property(GLOBAL PROPERTY BUNDLE_MUPDF_SOURCE_HASHES "${_new_entries}")
endfunction()

set(BUNDLED_ID "@rpath/libmupdf.dylib")

# ---------------------------------------------------------------------------
# Low-level helpers
# ---------------------------------------------------------------------------

# Read the install name (LC_ID_DYLIB) of a Mach-O library.
function(otool_D _lib _out_var)
    execute_process(
        COMMAND /usr/bin/otool -D "${_lib}"
        OUTPUT_VARIABLE _out
        OUTPUT_STRIP_TRAILING_WHITESPACE
        RESULT_VARIABLE _res)
    if(NOT _res EQUAL 0)
        message(FATAL_ERROR "bundle_mupdf: otool -D failed on ${_lib}")
    endif()
    string(REPLACE "\n" ";" _lines "${_out}")
    list(LENGTH _lines _n)
    set(_id "")
    if(_n GREATER 1)
        list(GET _lines 1 _id)
    endif()
    set(${_out_var} "${_id}" PARENT_SCOPE)
endfunction()

# Read the load commands (LC_LOAD_DYLIB) of a Mach-O library, EXCLUDING the
# library's own install name (the first line of otool -L).
function(otool_L _lib _out_var)
    execute_process(
        COMMAND /usr/bin/otool -L "${_lib}"
        OUTPUT_VARIABLE _out
        OUTPUT_STRIP_TRAILING_WHITESPACE
        RESULT_VARIABLE _res)
    if(NOT _res EQUAL 0)
        message(FATAL_ERROR "bundle_mupdf: otool -L failed on ${_lib}")
    endif()
    string(REPLACE "\n" ";" _lines "${_out}")
    list(REMOVE_AT _lines 0)          # line 0 is the library's own id
    set(_deps "")
    foreach(_l IN LISTS _lines)
        if(_l MATCHES "[ \t]+([^ (]+)")
            list(APPEND _deps "${CMAKE_MATCH_1}")
        endif()
    endforeach()
    set(${_out_var} "${_deps}" PARENT_SCOPE)
endfunction()

# Return the @rpath-style load name a dependency should get, or "" if the
# dependency must be left alone (system library / framework).
function(rpath_name_for _ref _out_var)
    if(_ref MATCHES "^/usr/lib/|^/System/|^/Library/|\\.framework/")
        set(${_out_var} "" PARENT_SCOPE)
        return()
    endif()
    if(_ref MATCHES "^(@rpath|@executable_path|@loader_path)/")
        set(${_out_var} "${_ref}" PARENT_SCOPE)
        return()
    endif()
    get_filename_component(_base "${_ref}" NAME)
    set(${_out_var} "@rpath/${_base}" PARENT_SCOPE)
endfunction()

# Resolve the on-disk file that provides a dependency reference. Handles
# stale absolute paths (a brew upgrade removed the versioned file) and
# bundle-relative references to missing files (a stale bundle from a
# previous run) by falling back to the newest Homebrew version still
# shipping a file with that basename.
function(resolve_dep _ref _owner _out_var)
    if(EXISTS "${_ref}")
        set(${_out_var} "${_ref}" PARENT_SCOPE)
        return()
    endif()
    get_filename_component(_base "${_ref}" NAME)
    # An already-bundled copy from a previous run is a valid replacement:
    # the file that referenced it was built against the same version.
    set(_cand "${DEST_DIR}/${_base}")
    if(EXISTS "${_cand}")
        set(${_out_var} "${_cand}" PARENT_SCOPE)
        return()
    endif()
    # Conda-forge and other relocatable libraries reference siblings via
    # @rpath/@loader_path; they live next to the original MuPDF library.
    set(_cand "${SRC_LIB_DIR}/${_base}")
    if(EXISTS "${_cand}")
        set(${_out_var} "${_cand}" PARENT_SCOPE)
        return()
    endif()
    # Brew Cellar: pick the most recently installed version still shipping it.
    file(GLOB _matches "/opt/homebrew/Cellar/*/*/lib/${_base}" "/usr/local/Cellar/*/*/lib/${_base}")
    if(_matches)
        list(SORT _matches ORDER DESCENDING)
        list(GET _matches 0 _best)
        set(${_out_var} "${_best}" PARENT_SCOPE)
        return()
    endif()
    message(FATAL_ERROR
        "bundle_mupdf: dependency '${_ref}' of ${_owner} no longer exists and "
        "no replacement was found in the bundle, next to ${SRC_LIB}, or in "
        "Homebrew's Cellar. Rebuild the project so it relinks against the "
        "current library versions, or restore the missing package.")
endfunction()

# Strip quarantine/FinderInfo xattrs (common inside iCloud Drive folders,
# where they make codesign fail) and ad-hoc re-sign a Mach-O file.
function(skin_and_sign _target)
    execute_process(COMMAND /bin/chmod u+w "${_target}" ERROR_QUIET)
    execute_process(COMMAND /usr/bin/xattr -cr "${_target}" RESULT_VARIABLE _xres)
    execute_process(COMMAND /usr/bin/codesign --force --sign - "${_target}" RESULT_VARIABLE _csres)
    if(NOT _csres EQUAL 0)
        message(WARNING "bundle_mupdf: ad-hoc re-sign of ${_target} failed")
    endif()
endfunction()

# ---------------------------------------------------------------------------
# Dependency closure bundling
# ---------------------------------------------------------------------------

# Ensure that every dependency of the bundled MuPDF library is copied into
# DEST_DIR, given an @rpath install name, and that every load command
# referencing an absolute (Homebrew) path is rewritten to @rpath/<basename>.
# Uses an iterative worklist, so the script cannot blow the CMake call stack
# no matter how tangled the dependency graph is.
function(bundle_closure)
    # Each entry is "owner|file|ref": the dylib whose load commands we are
    # fixing, its on-disk path (both are full paths; the root entry fixes
    # the snapshot itself), and its own @rpath install name.
    set(_queue "${DEST_LIB}|${DEST_LIB}|@rpath/libmupdf.dylib")
    # Basenames already bundled (dedup: multiple owners may share a dep).
    set(_visited "libmupdf.dylib")

    while(_queue)
        list(POP_FRONT _queue _entry)
        string(REPLACE "|" ";" _parts "${_entry}")
        list(GET _parts 0 _owner)
        list(GET _parts 1 _lib)
        list(GET _parts 2 _ref)
        get_filename_component(_lib_base "${_lib}" NAME)

        otool_L("${_lib}" _deps)
        foreach(_dep IN LISTS _deps)
            get_filename_component(_dep_base "${_dep}" NAME)
            # A dylib never depends on itself; every Homebrew dylib lists
            # its own (absolute) path among its load commands, so skip it —
            # otherwise the worklist would loop on self-references.
            if(_dep_base STREQUAL _lib_base)
                continue()
            endif()

            rpath_name_for("${_dep}" _newref)
            if(_newref STREQUAL "")
                continue()                      # system library / framework
            endif()

            set(_target "${DEST_DIR}/${_dep_base}")
            set(_changed FALSE)

            if(_dep MATCHES "^@rpath/")
                # Already bundle-relative. If the copy exists, queue it so its
                # own (still absolute) dependencies get fixed up too. If it is
                # missing (e.g. a stale bundle from a previous run references
                # a lib that was never copied), drop through and (re)create it
                # from the original absolute location.
                if(EXISTS "${_target}")
                    if(NOT _dep_base IN_LIST _visited)
                        list(APPEND _visited "${_dep_base}")
                        list(APPEND _queue "${_target}|${_target}|${_newref}")
                    endif()
                    continue()
                endif()
                # Missing @rpath target: fall back to resolving the original
                # absolute version of the same library.
                set(_src_real "${_dep}")
                resolve_dep("${_dep}" "${_lib}" _src_real)
                get_filename_component(_src_real "${_src_real}" REALPATH)
            else()
                # Absolute (Homebrew) reference: resolve to a real file.
                resolve_dep("${_dep}" "${_lib}" _src_real)
                get_filename_component(_src_real "${_src_real}" REALPATH)

                # Point this owner at the bundle-relative copy.
                if(NOT _newref STREQUAL _dep)
                    execute_process(
                        COMMAND /usr/bin/install_name_tool -change "${_dep}" "${_newref}" "${_lib}"
                        RESULT_VARIABLE _inres)
                    if(NOT _inres EQUAL 0)
                        message(FATAL_ERROR "bundle_mupdf: install_name_tool -change failed on ${_lib} (${_dep})")
                    endif()
                    set(_changed TRUE)
                endif()
            endif()

            # Refresh (or create) the bundled copy, then queue it for its own
            # dependency fix-up.
            if(NOT _dep_base IN_LIST _visited)
                list(APPEND _visited "${_dep_base}")
                file(SHA256 "${_src_real}" _src_hash)
                stamp_hash_get("${_dep_base}" _stamped_hash)
                set(_touched FALSE)
                set(_needs_copy TRUE)
                if(EXISTS "${_target}" AND _stamped_hash STREQUAL _src_hash)
                    set(_needs_copy FALSE)
                endif()
                if(_needs_copy)
                    file(REMOVE "${_target}")
                    execute_process(
                        COMMAND ${CMAKE_COMMAND} -E copy "${_src_real}" "${_target}"
                        RESULT_VARIABLE _copyres)
                    if(NOT _copyres EQUAL 0)
                        message(FATAL_ERROR "bundle_mupdf: copy failed: ${_src_real}")
                    endif()
                    stamp_hash_set("${_dep_base}" "${_src_hash}")
                    set(_touched TRUE)
                endif()
                # Give the copy the @rpath install name everyone references.
                otool_D("${_target}" _tgt_id)
                if(NOT _tgt_id STREQUAL _newref)
                    execute_process(
                        COMMAND /usr/bin/install_name_tool -id "${_newref}" "${_target}"
                        RESULT_VARIABLE _idres)
                    if(NOT _idres EQUAL 0)
                        message(FATAL_ERROR "bundle_mupdf: install_name_tool -id failed on ${_target}")
                    endif()
                    set(_touched TRUE)
                endif()
                if(_touched)
                    skin_and_sign("${_target}")
                endif()
                list(APPEND _queue "${_target}|${_target}|${_newref}")
            endif()

            if(_changed)
                skin_and_sign("${_lib}")
            endif()
        endforeach()
    endwhile()
endfunction()

# ---------------------------------------------------------------------------
# 1. Snapshot the exact linked MuPDF library (only re-copies when changed).
# ---------------------------------------------------------------------------
file(SHA256 "${SRC_LIB}" _src_hash)
stamp_hash_get("libmupdf.dylib" _stamped_hash)
set(_copy TRUE)
if(EXISTS "${DEST_LIB}" AND _stamped_hash STREQUAL _src_hash)
    set(_copy FALSE)
endif()
set(_dest_touched FALSE)
if(_copy)
    file(REMOVE "${DEST_LIB}")
    execute_process(
        COMMAND ${CMAKE_COMMAND} -E copy "${SRC_LIB}" "${DEST_LIB}"
        RESULT_VARIABLE _copyres)
    if(NOT _copyres EQUAL 0)
        message(FATAL_ERROR "bundle_mupdf: copy failed: ${SRC_LIB}")
    endif()
    stamp_hash_set("libmupdf.dylib" "${_src_hash}")
    set(_dest_touched TRUE)
    message(STATUS "bundle_mupdf: snapshot refreshed")
endif()

# 2. Give the snapshot a stable, rpath-relative install name.
otool_D("${DEST_LIB}" _dest_id)
if(NOT _dest_id STREQUAL BUNDLED_ID)
    execute_process(
        COMMAND /usr/bin/install_name_tool -id "${BUNDLED_ID}" "${DEST_LIB}"
        RESULT_VARIABLE _intres)
    if(NOT _intres EQUAL 0)
        message(FATAL_ERROR "bundle_mupdf: install_name_tool -id failed on ${DEST_LIB}")
    endif()
    set(_dest_touched TRUE)
endif()
# Modifying a dylib invalidates its (ad-hoc) signature; re-sign only when this
# run actually changed the copy.
if(_dest_touched)
    skin_and_sign("${DEST_LIB}")
endif()

# 3. Bundle the whole dependency closure of the snapshot.
bundle_closure()

# 4. Point BIN at the snapshot instead of the Homebrew path.
execute_process(
    COMMAND /usr/bin/otool -L "${BIN}"
    OUTPUT_VARIABLE _bin_deps
    OUTPUT_STRIP_TRAILING_WHITESPACE)
execute_process(
    COMMAND /usr/bin/otool -D "${SRC_LIB}"
    OUTPUT_VARIABLE _src_id_out
    OUTPUT_STRIP_TRAILING_WHITESPACE)
string(REPLACE "\n" ";" _id_lines "${_src_id_out}")
list(GET _id_lines 1 _src_id)

string(FIND "${_bin_deps}" "${_src_id}" _bin_ref_pos)
if(NOT _bin_ref_pos EQUAL -1)
    execute_process(
        COMMAND /usr/bin/install_name_tool -change "${_src_id}" "${BUNDLED_ID}" "${BIN}"
        RESULT_VARIABLE _change_result)
    if(NOT _change_result EQUAL 0)
        message(FATAL_ERROR "bundle_mupdf: install_name_tool -change failed on ${BIN}")
    endif()

    # 5. Modifying a Mach-O invalidates its (ad-hoc) signature; re-sign it.
    skin_and_sign("${BIN}")

    # If BIN lives inside a .app bundle, the bundle seal must be refreshed
    # too (always after every inner binary has been signed).
    string(FIND "${BIN}" ".app/Contents/MacOS/" _app_pos)
    if(NOT _app_pos EQUAL -1)
        string(SUBSTRING "${BIN}" 0 ${_app_pos} _bundle_dir)
        string(APPEND _bundle_dir ".app")
        # Detritus xattrs (e.g. from iCloud Drive) also break bundle signing.
        execute_process(COMMAND /usr/bin/xattr -cr "${_bundle_dir}")
        execute_process(
            COMMAND /usr/bin/codesign --force --sign - "${_bundle_dir}"
            RESULT_VARIABLE _csb_result)
        if(NOT _csb_result EQUAL 0)
            message(WARNING "bundle_mupdf: ad-hoc re-sign of ${_bundle_dir} failed")
        endif()
    endif()
endif()

# Persist the source-hash map so subsequent runs can skip unchanged copies.
get_property(_stamp_entries GLOBAL PROPERTY BUNDLE_MUPDF_SOURCE_HASHES)
if(_stamp_entries)
    list(SORT _stamp_entries)
    set(_stamp_content "")
    foreach(_entry IN LISTS _stamp_entries)
        string(APPEND _stamp_content "${_entry}\n")
    endforeach()
    set(_old_content "")
    if(EXISTS "${STAMP_FILE}")
        file(READ "${STAMP_FILE}" _old_content)
    endif()
    if(NOT _old_content STREQUAL _stamp_content)
        file(WRITE "${STAMP_FILE}" "${_stamp_content}")
    endif()
endif()
