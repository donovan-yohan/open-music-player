cmake_minimum_required(VERSION 3.22)
project(soundq_device_host LANGUAGES C CXX)
set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)
option(SQ_DEVICE_TESTS "Build offline host tests (never start an OS device)" ON)
option(SQ_DEVICE_SANITIZE "Enable ASan/UBSan in native host tests" OFF)
if(ANDROID AND ANDROID_PLATFORM_LEVEL LESS 26)
  message(FATAL_ERROR "AAudio host requires Android API 26 or newer")
endif()
if(SQ_DEVICE_SANITIZE)
  add_compile_options(-fsanitize=address,undefined -fno-omit-frame-pointer)
  add_link_options(-fsanitize=address,undefined)
endif()
set(SQ_HOST_WARNINGS -Wall -Wextra -Wpedantic -Werror)
# Source-build pinned target libraries, without propagating host -Werror upstream.
set(SQ_OPUS_BUILD_SHARED OFF CACHE BOOL "Standalone decoder is not packaged" FORCE)
add_subdirectory(../opus_decoder opus_decoder)
function(sq_host_decoder target)
  target_compile_options(${target} PRIVATE ${SQ_HOST_WARNINGS})
  target_link_libraries(${target} PRIVATE sq_opus_decoder)
  # The decoder ABI is looked up from Dart, so the linker sees no C reference.
  # All decoder exports share one C object. -u retains that object on CMake 3.22.
  if(APPLE)
    target_link_options(${target} PRIVATE "-Wl,-u,_sq_opus_decoder_open")
  else()
    target_link_options(${target} PRIVATE "-Wl,-u,sq_opus_decoder_open")
  endif()
endfunction()
find_package(Threads REQUIRED)
set(MIX_ROOT "${CMAKE_CURRENT_SOURCE_DIR}/../mix_renderer")
set(HOST_COMMON src/device_host.cpp src/device_render.cpp)
function(sq_host_signed_transport target)
  set(TRANSPORT_ROOT "${CMAKE_CURRENT_SOURCE_DIR}/../transport")
  if(NOT TARGET sq_file_decoder)
    set(SQ_FILE_BUILD_SHARED OFF)
    add_subdirectory(../file_decoder file_decoder)
  endif()
  target_sources(${target} PRIVATE src/device_transport.cpp src/device_transport_file.cpp
    "${TRANSPORT_ROOT}/src/soundq_transport.cpp")
  target_include_directories(${target} PRIVATE "${TRANSPORT_ROOT}/include")
  target_compile_definitions(${target} PRIVATE SQ_DEVICE_SIGNED_TRANSPORT)
  target_link_libraries(${target} PRIVATE sq_file_decoder)
  if(APPLE)
    # The portable decoder is a private backend of this transport, not an
    # additional dynamic ABI for Runner. Keep the prior Opus exports intact.
    target_link_options(${target} PRIVATE "-Wl,-unexported_symbol,_sq_file_decoder_*")
  endif()
endfunction()
# Explicit test-only mode has no OS linkage and is never packaged for devices.
option(SQ_DEVICE_FFI_FAKE_ONLY "Build only the offline Dart FFI fake-platform library" OFF)
if(SQ_DEVICE_FFI_FAKE_ONLY OR (APPLE AND NOT ANDROID AND SQ_DEVICE_TESTS))
  add_library(ffi_actual_core OBJECT "${MIX_ROOT}/src/soundq_mix.cpp")
  target_compile_definitions(ffi_actual_core PRIVATE SQ_BUILD sq_render=sq_ffi_actual_render)
  target_include_directories(ffi_actual_core PRIVATE "${MIX_ROOT}/include")
  set_target_properties(ffi_actual_core PROPERTIES POSITION_INDEPENDENT_CODE ON)
  target_compile_options(ffi_actual_core PRIVATE ${SQ_HOST_WARNINGS})
  add_library(soundq_device_ffi_fake SHARED ${HOST_COMMON} tests/ffi_fake_platform.cpp
    $<TARGET_OBJECTS:ffi_actual_core>)
  target_compile_definitions(soundq_device_ffi_fake PRIVATE SQ_BUILD)
  target_include_directories(soundq_device_ffi_fake PRIVATE include src "${MIX_ROOT}/include")
  target_link_libraries(soundq_device_ffi_fake PRIVATE Threads::Threads)
  sq_host_decoder(soundq_device_ffi_fake)
  if(NOT ANDROID)
    sq_host_signed_transport(soundq_device_ffi_fake)
    set_target_properties(soundq_device_ffi_fake PROPERTIES CXX_VISIBILITY_PRESET hidden
      VISIBILITY_INLINES_HIDDEN ON)
    if(SQ_DEVICE_TESTS)
      enable_testing()
      target_compile_definitions(soundq_device_ffi_fake PRIVATE SQ_DEVICE_SIGNED_TEST_HOOKS
        SOUNDQ_TRANSPORT_TEST_BARRIERS=1)
      add_executable(device_signed_transport tests/signed_transport.c)
      target_compile_features(device_signed_transport PRIVATE c_std_11)
      target_include_directories(device_signed_transport PRIVATE include "${MIX_ROOT}/include")
      target_compile_options(device_signed_transport PRIVATE ${SQ_HOST_WARNINGS} -UNDEBUG)
      target_link_libraries(device_signed_transport PRIVATE soundq_device_ffi_fake Threads::Threads m)
      add_test(NAME device_signed_transport COMMAND device_signed_transport)
      add_test(NAME device_signed_paused_scratch COMMAND device_signed_transport paused)
      add_test(NAME device_signed_stationary_watchdog COMMAND device_signed_transport watchdog)
      add_test(NAME device_signed_base_speed COMMAND device_signed_transport base_speed)
      add_test(NAME device_file_scratch_base_speed COMMAND device_signed_transport
        file_scratch_base_speed "${CMAKE_CURRENT_BINARY_DIR}")
      set_tests_properties(device_signed_transport device_signed_paused_scratch
        device_signed_stationary_watchdog device_signed_base_speed device_file_scratch_base_speed PROPERTIES TIMEOUT 30)
      foreach(release end cancel)
        set(case device_resident_endpoint_${release})
        add_test(NAME ${case} COMMAND device_signed_transport resident_endpoint ${release})
        set_tests_properties(${case} PROPERTIES TIMEOUT 30)
        foreach(intent playing paused)
          set(case device_file_endpoint_${release}_${intent})
          add_test(NAME ${case} COMMAND device_signed_transport file_endpoint
            "${CMAKE_CURRENT_BINARY_DIR}" ${release} ${intent})
          set_tests_properties(${case} PROPERTIES TIMEOUT 30)
        endforeach()
      endforeach()
      add_executable(device_file_transport tests/file_transport.cpp)
      target_include_directories(device_file_transport PRIVATE include "${MIX_ROOT}/include" ../file_decoder/include)
      target_compile_options(device_file_transport PRIVATE ${SQ_HOST_WARNINGS} -UNDEBUG)
      target_link_libraries(device_file_transport PRIVATE soundq_device_ffi_fake Threads::Threads)
      foreach(case whole starvation custody failures seek_race changed_file stale_window stale_guard_tap)
        add_test(NAME device_file_${case} COMMAND device_file_transport "${CMAKE_CURRENT_BINARY_DIR}" ${case})
        set_tests_properties(device_file_${case} PROPERTIES TIMEOUT 30)
      endforeach()
      add_executable(device_two_slot_file_transport tests/two_slot_file_transport.cpp)
      target_include_directories(device_two_slot_file_transport PRIVATE include "${MIX_ROOT}/include")
      target_compile_options(device_two_slot_file_transport PRIVATE ${SQ_HOST_WARNINGS} -UNDEBUG)
      target_link_libraries(device_two_slot_file_transport PRIVATE soundq_device_ffi_fake Threads::Threads ${CMAKE_DL_LIBS})
      add_test(NAME device_two_slot_file_transport COMMAND device_two_slot_file_transport "${CMAKE_CURRENT_BINARY_DIR}")
      set_tests_properties(device_two_slot_file_transport PROPERTIES TIMEOUT 30)
      foreach(case replace replace_renewed vacant vacant_close_retry refill_pressure refill_edge refill_turn refill_short)
        add_test(NAME device_two_slot_${case} COMMAND device_two_slot_file_transport "${CMAKE_CURRENT_BINARY_DIR}" ${case})
        set_tests_properties(device_two_slot_${case} PROPERTIES TIMEOUT 30)
      endforeach()
      add_executable(device_mixer_transport tests/mixer_transport.cpp)
      target_include_directories(device_mixer_transport PRIVATE include "${MIX_ROOT}/include" ../transport/include)
      target_compile_options(device_mixer_transport PRIVATE ${SQ_HOST_WARNINGS} -UNDEBUG)
      target_link_libraries(device_mixer_transport PRIVATE soundq_device_ffi_fake Threads::Threads ${CMAKE_DL_LIBS})
      foreach(case music_jumps meters meter_hold crossfader headroom strips strip_gain custody neutral signed_stem_windows close_race close_custody
          wet_return_current wet_return_fifo wet_return_snapshot wet_return_split wet_return_cas wet_return_selected
          wet_return_fault_stereo wet_return_fault_quad wet_return_pause_stereo wet_return_pause_quad
          wet_return_over_cap wet_return_refill wet_return_refill_split wet_return_peer wet_return_traversal
          wet_return_epoch_split wet_return_fault_late wet_return_solo_peak
          stem_cue_A stem_cue_B stem_rim_A stem_rim_B stem_top_A stem_top_B stem_range_A stem_range_B
          wet_taper_resume wet_taper_peer_edge wet_taper_extension wet_taper_withdraw wet_taper_fault wet_taper_split wet_taper_seek wet_taper_peer
          stereo_pfl_refused pfl_exact pfl_blend pfl_blend_peak pfl_blend_meters wet_return_pfl_blend
          pfl_replacement pfl_refusal pfl_route close_master_pfl
          close_quantum_peer_eof_later close_quantum_peer_eof_late_a close_quantum_peer_eof_same
          close_quantum_peer_eof_earlier close_quantum_peer_eof_pfl close_quantum_peer_eof_peer_master
          close_quantum_peer_eof_stereo close_discrete_eof_fences
          close_master_a close_master_b close_master_frontiers close_master_assignments
          close_master_silence close_master_scratch close_master_window
          close_release_a_end close_release_a_cancel close_release_b_end close_release_b_cancel
          close_release_mixed close_release_forward_unsettled close_release_settled_a close_release_settled_b
          close_release_base_pace close_release_rim_return close_release_muted_peer
          close_release_split_end close_release_split_cancel close_release_split_later
          close_master_split_a close_master_split_b close_master_split_mixed close_master_split_frontier
          close_master_split_traversal close_master_split_route close_master_split_retire
          close_master_split_silent_prefix
          played_a played_b played_both played_order played_cancel played_refusals played_missing played_eof
          played_replacement played_handback played_discrete played_saturation
          played_reader_open played_reader_destination
          vacant_continue_stereo vacant_continue_retained vacant_continue_replace vacant_continue_replace_quad
          vacant_continue_truncate_stereo vacant_continue_split_stereo vacant_continue_suppress_quad
          vacant_continue_occupied vacant_continue_eof vacant_continue_stale_a vacant_continue_stale_b
          vacant_continue_staged vacant_continue_stage_aba vacant_continue_phones_only vacant_continue_pending vacant_continue_retry
          vacant_continue_played)
        add_test(NAME device_mixer_${case} COMMAND device_mixer_transport "${CMAKE_CURRENT_BINARY_DIR}" ${case})
        set_tests_properties(device_mixer_${case} PROPERTIES TIMEOUT 30)
      endforeach()
      add_test(NAME device_mixer_close_release_unknown
        COMMAND device_mixer_transport "${CMAKE_CURRENT_BINARY_DIR}" close_release_b_canel)
      set_tests_properties(device_mixer_close_release_unknown PROPERTIES WILL_FAIL TRUE TIMEOUT 30)
      add_executable(device_master_quantum tests/master_quantum.cpp src/device_render.cpp
        ../transport/src/soundq_transport.cpp "${MIX_ROOT}/src/soundq_mix.cpp")
      target_compile_definitions(device_master_quantum PRIVATE SQ_DEVICE_SIGNED_TRANSPORT)
      target_include_directories(device_master_quantum PRIVATE include src ../transport/include "${MIX_ROOT}/include")
      target_compile_options(device_master_quantum PRIVATE ${SQ_HOST_WARNINGS} -UNDEBUG)
      target_link_libraries(device_master_quantum PRIVATE Threads::Threads)
      add_test(NAME device_master_quantum COMMAND device_master_quantum)
      set_tests_properties(device_master_quantum PROPERTIES TIMEOUT 30)
      add_executable(device_manual_loop_transport tests/manual_loop_transport.cpp)
      target_include_directories(device_manual_loop_transport PRIVATE include "${MIX_ROOT}/include")
      target_compile_options(device_manual_loop_transport PRIVATE ${SQ_HOST_WARNINGS} -UNDEBUG)
      target_link_libraries(device_manual_loop_transport PRIVATE soundq_device_ffi_fake Threads::Threads ${CMAKE_DL_LIBS})
      foreach(slot A B)
        add_test(NAME device_manual_loop_${slot} COMMAND device_manual_loop_transport "${CMAKE_CURRENT_BINARY_DIR}" ${slot})
        add_test(NAME device_hotcue_${slot} COMMAND device_manual_loop_transport "${CMAKE_CURRENT_BINARY_DIR}" ${slot} hotcue)
        add_test(NAME device_beat_loop_${slot} COMMAND device_manual_loop_transport "${CMAKE_CURRENT_BINARY_DIR}" ${slot} beatloop)
        add_test(NAME device_transport_cue_${slot} COMMAND device_manual_loop_transport "${CMAKE_CURRENT_BINARY_DIR}" ${slot} transport-cue)
        add_test(NAME device_transport_cue_nonresident_${slot} COMMAND device_manual_loop_transport "${CMAKE_CURRENT_BINARY_DIR}" ${slot} nonresident-cue)
        set_tests_properties(device_manual_loop_${slot} device_hotcue_${slot} device_transport_cue_${slot} device_transport_cue_nonresident_${slot} device_beat_loop_${slot} PROPERTIES TIMEOUT 30)
      endforeach()
      add_test(NAME device_traversal_play_pause_B
        COMMAND device_manual_loop_transport "${CMAKE_CURRENT_BINARY_DIR}" B play_pause)
      set_tests_properties(device_traversal_play_pause_B PROPERTIES TIMEOUT 30)
      find_program(SQ_FILE_TEST_FFMPEG ffmpeg)
      set(mp3_fixture_script "${CMAKE_CURRENT_SOURCE_DIR}/tests/file_transport_mp3.cmake")
      if(SQ_FILE_TEST_FFMPEG)
        # An encoder listing alone doesn't prove the filters, muxing or
        # reference decode are available. Try the same pipeline at tiny scale.
        execute_process(COMMAND "${CMAKE_COMMAND}" "-DFFMPEG=${SQ_FILE_TEST_FFMPEG}"
          "-DFIXTURE_DIR=${CMAKE_CURRENT_BINARY_DIR}/mp3-preflight" -DCHECK_ONLY=ON
          -P "${mp3_fixture_script}" RESULT_VARIABLE mp3_preflight ERROR_VARIABLE mp3_error TIMEOUT 10)
        if(mp3_preflight STREQUAL "0")
          add_test(NAME device_file_mp3 COMMAND "${CMAKE_COMMAND}"
            "-DFFMPEG=${SQ_FILE_TEST_FFMPEG}" "-DPROBE=$<TARGET_FILE:device_file_transport>"
            "-DFIXTURE_DIR=${CMAKE_CURRENT_BINARY_DIR}/mp3-fixture" -P "${mp3_fixture_script}")
          set_tests_properties(device_file_mp3 PROPERTIES TIMEOUT 30)
        else()
          string(STRIP "${mp3_error}" mp3_error)
          message(STATUS "device_file_mp3 not registered (FFmpeg fixture preflight: ${mp3_preflight}): ${mp3_error}")
        endif()
      endif()
    endif()
  endif()
endif()
if(SQ_DEVICE_FFI_FAKE_ONLY)
  return()
endif()
if(APPLE AND NOT ANDROID AND SQ_DEVICE_TESTS)
  enable_testing()
  # Use the shipping Apple producer, with SDK-typed test definitions in place
  # of all AudioObject/AudioUnit symbols. Never link HAL for this executable.
  add_executable(device_apple_route_lifetime tests/apple_route_lifetime.cpp ${HOST_COMMON}
    src/device_apple.cpp "${MIX_ROOT}/src/soundq_mix.cpp")
  sq_host_signed_transport(device_apple_route_lifetime)
  target_compile_definitions(device_apple_route_lifetime PRIVATE SQ_BUILD dispatch_sync=sq_test_dispatch_sync)
  target_include_directories(device_apple_route_lifetime PRIVATE include "${MIX_ROOT}/include")
  target_compile_options(device_apple_route_lifetime PRIVATE ${SQ_HOST_WARNINGS} -fblocks -UNDEBUG)
  target_link_libraries(device_apple_route_lifetime PRIVATE Threads::Threads "-framework CoreFoundation")
  foreach(case stereo_default explicit_default explicit_inventory alive abnormal uid gone duplicate translated
      stream stream_notice rate physical virtual client hardware binding map changed_before_start
      vanished mixed_retirement close_refusal close_system_invalid close_queue)
    add_test(NAME device_apple_route_${case} COMMAND device_apple_route_lifetime ${case})
    set_tests_properties(device_apple_route_${case} PROPERTIES TIMEOUT 20)
  endforeach()
endif()
# Compile the existing core translation unit, not its offline test project.
# One shared object exports core + device C ABI; never load two core instances.
add_library(soundq_device SHARED ${HOST_COMMON} "${MIX_ROOT}/src/soundq_mix.cpp")
target_compile_definitions(soundq_device PRIVATE SQ_BUILD)
target_include_directories(soundq_device PUBLIC include "${MIX_ROOT}/include")
target_link_libraries(soundq_device PRIVATE Threads::Threads)
sq_host_decoder(soundq_device)
set_target_properties(soundq_device PROPERTIES CXX_VISIBILITY_PRESET hidden
  VISIBILITY_INLINES_HIDDEN ON POSITION_INDEPENDENT_CODE ON)
if(ANDROID)
  target_sources(soundq_device PRIVATE src/device_android.cpp)
  target_link_libraries(soundq_device PRIVATE aaudio)
elseif(APPLE)
  target_sources(soundq_device PRIVATE src/device_apple.cpp)
  sq_host_signed_transport(soundq_device)
  target_compile_options(soundq_device PRIVATE -fblocks ${SQ_HOST_WARNINGS})
  target_link_libraries(soundq_device PRIVATE "-framework AudioToolbox" "-framework CoreAudio" "-framework CoreFoundation")
else()
  message(FATAL_ERROR "Native device output is implemented only for macOS and Android")
endif()
if(SQ_DEVICE_TESTS AND NOT ANDROID)
  enable_testing()
  add_executable(device_invalid_config tests/invalid_config.cpp)
  target_link_libraries(device_invalid_config PRIVATE soundq_device)
  target_compile_options(device_invalid_config PRIVATE ${SQ_HOST_WARNINGS})
  add_test(NAME device_invalid_config COMMAND device_invalid_config)
  add_executable(device_pfl_abi tests/pfl_abi.c)
  target_compile_features(device_pfl_abi PRIVATE c_std_11)
  target_compile_options(device_pfl_abi PRIVATE ${SQ_HOST_WARNINGS} -UNDEBUG)
  target_link_libraries(device_pfl_abi PRIVATE soundq_device)
  add_test(NAME device_pfl_abi COMMAND device_pfl_abi)
  add_executable(device_callback tests/render_callback.cpp src/device_render.cpp
    "${MIX_ROOT}/src/soundq_mix.cpp")
  add_executable(device_lifecycle tests/lifecycle.cpp ${HOST_COMMON}
    "${MIX_ROOT}/src/soundq_mix.cpp")
  foreach(target device_callback device_lifecycle)
    target_compile_options(${target} PRIVATE ${SQ_HOST_WARNINGS})
    target_include_directories(${target} PRIVATE include src "${MIX_ROOT}/include")
    target_link_libraries(${target} PRIVATE Threads::Threads)
    add_test(NAME ${target} COMMAND ${target})
  endforeach()
  set_tests_properties(device_invalid_config device_pfl_abi device_callback device_lifecycle PROPERTIES TIMEOUT 30)
endif()
