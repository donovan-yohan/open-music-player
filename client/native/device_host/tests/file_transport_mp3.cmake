# Synthetic fixtures only; never opens a device or reads a user's library.
file(MAKE_DIRECTORY "${FIXTURE_DIR}")
set(mp3 "${FIXTURE_DIR}/synthetic.mp3")
set(reference "${FIXTURE_DIR}/ffmpeg.f32")
if(CHECK_ONLY)
  set(samples 4096)
else()
  set(samples 288137)
endif()
execute_process(COMMAND "${FFMPEG}" -nostdin -hide_banner -loglevel error -y
  -f lavfi -i "aevalsrc=0.31*sin(2*PI*281*t)|0.27*cos(2*PI*509*t):s=44100"
  -af "atrim=end_sample=${samples}" -c:a libmp3lame -b:a 192k "${mp3}"
  COMMAND_ERROR_IS_FATAL ANY)
execute_process(COMMAND "${FFMPEG}" -nostdin -hide_banner -loglevel error -y
  -i "${mp3}" -map_metadata -1 -c:a pcm_f32le -f f32le "${reference}"
  COMMAND_ERROR_IS_FATAL ANY)
if(CHECK_ONLY)
  file(SIZE "${reference}" reference_bytes)
  if(reference_bytes EQUAL 0)
    message(FATAL_ERROR "FFmpeg produced no MP3 reference PCM")
  endif()
else()
  execute_process(COMMAND "${PROBE}" "${mp3}" mp3 "${reference}" COMMAND_ERROR_IS_FATAL ANY)
endif()
file(REMOVE "${mp3}" "${reference}")
