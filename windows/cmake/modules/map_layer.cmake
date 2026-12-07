# Desktop Map occlusion (core/map_source_cutout.hpp; Mac HUDSourceWatchView
# desktopMapOcclusion and SystemHUDView.applySourceMapOcclusion). Every module
# canvas is composed above the source shell, as the Mac stacks its module
# layers above HUDSourceWatchView; the redesigned Map fills the 860 px backdrop
# disc and reaches over the Storage and Activity Monitor plates below it. While
# the Map is presented (at rest and during its switches) those plates stay
# above the whole module and its contrast: the host cut of their projected
# sprite-mesh boundaries over the static box plane (native/map_scene) and
# presses inside them left to the navigation (tools/map_owner covers/pointer).
# The host hands the Map its presented source frame (MapOwnerOptions::sourceFrame).
add_library(hud_map_cutout core/map_source_cutout.cpp)
target_include_directories(hud_map_cutout PUBLIC ${CMAKE_CURRENT_SOURCE_DIR})
target_link_libraries(hud_map_cutout PUBLIC hud_source_motion)
add_library(hud_host_plate_cut native/host_plate_cut.cpp)
target_include_directories(hud_host_plate_cut PUBLIC ${CMAKE_CURRENT_SOURCE_DIR})
target_link_libraries(hud_host_plate_cut PUBLIC hud_map_cutout)
if(WIN32)
  target_compile_definitions(hud_host_plate_cut PRIVATE UNICODE _UNICODE NOMINMAX)
  target_link_libraries(hud_host_plate_cut PUBLIC hud_native)
endif()
target_link_libraries(hud_map_scene PUBLIC hud_host_plate_cut)
if(BUILD_TESTING)
  # tools/map_cutout_reference.py -> tests/fixtures/map_cutout_source.json
  add_executable(map_cutout_tests tests/map_cutout_tests.cpp)
  target_link_libraries(map_cutout_tests PRIVATE hud_map_cutout)
  add_test(NAME map_cutout_contracts COMMAND map_cutout_tests ${CMAKE_CURRENT_SOURCE_DIR}/tests/fixtures/map_cutout_source.json)
endif()
# The same cut over the packaged source shell at rest on several displays:
# the runtime scene's plates are found, the Map's circle reaches over them,
# and with the presented frame they are drawn and pressed above the Map.
if(WIN32 AND BUILD_TESTING AND TARGET hud_map_owner AND TARGET hud_watch_runtime)
  add_executable(map_occlusion_tests tests/map_occlusion_tests.cpp)
  target_compile_definitions(map_occlusion_tests PRIVATE UNICODE _UNICODE NOMINMAX)
  target_link_libraries(map_occlusion_tests PRIVATE hud_map_owner hud_watch_runtime)
  add_test(NAME map_occlusion_contracts COMMAND map_occlusion_tests ${CMAKE_CURRENT_SOURCE_DIR}/native/hud.hlsl
    "${ehud_app_inputs}/runtime-compiled-animation")
  set_tests_properties(map_occlusion_contracts PROPERTIES TIMEOUT 300)
endif()
# Pin pulse cadence: the pulse is ambient motion presented at the host's 30 Hz
# ambient cadence (the Mac runs it as a compositor animation), while camera
# moves, button motion and marker style transitions stay display-paced. A
# scheduling contract through the host's FrameWakePlan/DisplayPacing, then a
# short hidden trace on the real clock through the production OverlayHost
# scheduling (offscreen, 165 Hz) with the CPU per window. A longer GPU trace:
#   map_pulse_cadence_tests <native/hud.hlsl> --trace-seconds 5 --hardware
if(WIN32 AND BUILD_TESTING AND TARGET hud_map_owner)
  add_executable(map_pulse_cadence_tests tests/map_pulse_cadence_tests.cpp)
  target_compile_definitions(map_pulse_cadence_tests PRIVATE UNICODE _UNICODE NOMINMAX)
  target_link_libraries(map_pulse_cadence_tests PRIVATE hud_map_owner)
  add_test(NAME map_pulse_cadence_contracts COMMAND map_pulse_cadence_tests ${CMAKE_CURRENT_SOURCE_DIR}/native/hud.hlsl)
  set_tests_properties(map_pulse_cadence_contracts PROPERTIES TIMEOUT 300)
endif()
