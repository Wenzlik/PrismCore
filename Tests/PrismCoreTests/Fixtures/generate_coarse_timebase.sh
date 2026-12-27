#!/bin/sh
set -eu
# Coarse time base fixture (SoftwareCadenceTests): 2 s of 24 fps H.264 in an MP4
# with a 1/100 s timescale and one keyframe. Frame 3 is due at 125 ms and
# written as 130, so the frame grid moves it 5 ms: far more than Matroska's 0.5.
ffmpeg -hide_banner -loglevel error \
  -f lavfi -i "testsrc2=s=160x90:r=24:d=2" \
  -c:v libx264 -preset veryfast -crf 35 -pix_fmt yuv420p -bf 0 -g 48 -bitexact \
  -video_track_timescale 100 -y "Tests/PrismCoreTests/Fixtures/h264_24fps_timebase100.mp4"
