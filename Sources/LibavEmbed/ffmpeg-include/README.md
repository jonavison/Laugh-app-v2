FFmpeg 8.1.1 public headers (LGPL-2.1+), pinned to the bundled `codec-tools/lib` dylibs
(libavformat 62, libavcodec 62, libavutil 60). `lav_embed.c` refuses to run against a
different major version. Update these together with the bundled FFmpeg.
