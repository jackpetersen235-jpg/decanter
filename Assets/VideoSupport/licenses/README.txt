Movie playback for the Windows games Decanter runs: an unmodified subset of the official GStreamer
1.28.10 package for macOS (x86_64 part only). The only change is where the libraries look for each
other (an added @loader_path search path) and a fresh ad-hoc signature.

Component                              License                          Text
GStreamer, its plugins, gst-inspect    LGPL 2.1 or later                LGPL-2.1.txt
FFmpeg (libav*, libsw*; LGPL build)    LGPL 2.1 or later                LGPL-2.1.txt
GLib (glib, gobject, gio, gmodule)     LGPL 2.1 or later                LGPL-2.1.txt
libintl                                LGPL 2.1 or later                LGPL-2.1.txt
ORC                                    BSD                              orc.txt
PCRE2                                  BSD                              pcre2.txt
Opus                                   BSD                              opus.txt
Ogg, Vorbis, Theora                    BSD                              ogg.txt, vorbis.txt, theora.txt
libffi                                 MIT                              libffi.txt
bzip2                                  bzip2 (BSD-like)                 bzip2.txt
zlib                                   zlib                             zlib.txt

Source code
  The package these files come from:  https://gstreamer.freedesktop.org/data/pkg/osx/1.28.10/
  GStreamer's source releases:        https://gstreamer.freedesktop.org/src/
  Exact versions, patches and build recipes of every component above, FFmpeg included:
                                      https://gitlab.freedesktop.org/gstreamer/cerbero/-/tree/1.28.10
  How Decanter picks the files:       Scripts/build-video-support.sh in Decanter's own source

You may replace these libraries with your own builds: they are ordinary files in
~/Library/Application Support/Decanter/Wine/Libraries/Wine/lib/gstreamer.
