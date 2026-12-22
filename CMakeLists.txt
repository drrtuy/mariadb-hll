# Copyright (c) 2026, drrtuy@gmail.com
# Copyright (c) 2026, MariaDB Foundation
#
# This program is free software; you can redistribute it and/or modify
# it under the terms of the GNU General Public License as published by
# the Free Software Foundation; version 2 of the License.
#
# This program is distributed in the hope that it will be useful,
# but WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
# GNU General Public License for more details.
#
# You should have received a copy of the GNU General Public License
# along with this program; if not, write to the Free Software
# Foundation, Inc., 51 Franklin Street, Fifth Floor, Boston, MA  02110-1335  USA

cmake_minimum_required(VERSION 3.12)
project(type_hll LANGUAGES C CXX)
SET(CPACK_SET_DESTDIR ON CACHE BOOL "Stage absolute install paths safely" FORCE)
find_package(mariadb-plugin REQUIRED)
INCLUDE("${CMAKE_CURRENT_SOURCE_DIR}/VERSIONS")
STRING(REGEX MATCH "^[0-9]+\\.[0-9]+\\.[0-9]+" HLL_PLUGIN_CMAKE_VERSION "${HLL_PLUGIN_VERSION}")
INCLUDE("${CMAKE_CURRENT_SOURCE_DIR}/cmake/hll-release.cmake")
INCLUDE(CheckCXXCompilerFlag)

OPTION(WITH_UNIT_TESTS "Build HLL unit tests" OFF)
OPTION(HLL_WERROR "Treat compiler warnings as errors" OFF)

CHECK_CXX_COMPILER_FLAG("-std=c++17" have_CXX__std_c__17)
IF(NOT have_CXX__std_c__17)
  MESSAGE(FATAL_ERROR "type_hll: C++ compiler does not support -std=c++17")
ENDIF()

IF(NOT CMAKE_BUILD_TYPE AND NOT CMAKE_CONFIGURATION_TYPES)
  SET(CMAKE_C_FLAGS "${CMAKE_C_FLAGS} -O2")
  SET(CMAKE_CXX_FLAGS "${CMAKE_CXX_FLAGS} -O2")
ENDIF()

IF(INSTALL_LAYOUT STREQUAL "STANDALONE" AND NOT DEFINED INSTALL_SYSCONF2DIR)
  SET(INSTALL_SYSCONF2DIR "etc/my.cnf.d")
ENDIF()

IF(RPM)
  SET(INSTALL_MYSQLTESTDIR "")
ENDIF()

SET(HLL_CORE_SOURCES hll.cc hll_codec.cc)

MARIADB_ADD_PLUGIN(type_hll
                   plugin.cc sql_type_hll.cc item_hllfunc.cc ${HLL_CORE_SOURCES}
                   MODULE_ONLY RECOMPILE_FOR_EMBEDDED
                   AUTHOR "drrtuy"
                   VERSION "${HLL_PLUGIN_CMAKE_VERSION}"
                   DESCRIPTION "HyperLogLog data type and functions")
hll_apply_release_version(type_hll)

MACRO(hll_setup_target _target)
  SET_TARGET_PROPERTIES(${_target} PROPERTIES
    CXX_STANDARD 17
    CXX_STANDARD_REQUIRED ON
    POSITION_INDEPENDENT_CODE ON
  )
  TARGET_INCLUDE_DIRECTORIES(${_target} PRIVATE ${CMAKE_CURRENT_SOURCE_DIR})
  IF(WITH_ASAN)
    TARGET_COMPILE_OPTIONS(${_target} PRIVATE -fsanitize=address)
    TARGET_LINK_OPTIONS(${_target} PRIVATE -fsanitize=address)
  ENDIF()
  IF(WITH_UBSAN)
    TARGET_COMPILE_OPTIONS(${_target} PRIVATE -fsanitize=undefined)
    TARGET_LINK_OPTIONS(${_target} PRIVATE -fsanitize=undefined)
  ENDIF()
  IF(HLL_WERROR)
    TARGET_COMPILE_OPTIONS(${_target} PRIVATE -Werror)
  ENDIF()
ENDMACRO()

IF(TARGET type_hll)
  hll_setup_target(type_hll)
ENDIF()

ADD_LIBRARY(hll_core STATIC EXCLUDE_FROM_ALL ${HLL_CORE_SOURCES} tap.c)
TARGET_LINK_LIBRARIES(hll_core PUBLIC mariadb_private mysqlservices)
hll_setup_target(hll_core)

IF(WITH_UNIT_TESTS)
  ADD_EXECUTABLE(hll-t hll-t.cc)
  ENABLE_TESTING()
  ADD_TEST(NAME hll-t COMMAND hll-t)
ELSE()
  ADD_EXECUTABLE(hll-t EXCLUDE_FROM_ALL hll-t.cc)
ENDIF()
TARGET_LINK_LIBRARIES(hll-t PRIVATE hll_core m)
hll_setup_target(hll-t)

include(CPack)
