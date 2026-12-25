export type TestVideo = { title: string; format: string; uri: string };

/** Public HLS streams covering each way segments can be packaged. */
export const testVideos: TestVideo[] = [
  {
    title: "Apple BipBop",
    format: "fMP4, one file with byte ranges",
    uri: "https://devstreaming-cdn.apple.com/videos/streaming/examples/img_bipbop_adv_example_fmp4/master.m3u8",
  },
  {
    title: "Big Buck Bunny",
    format: "MPEG-TS",
    uri: "https://test-streams.mux.dev/x36xhzz/x36xhzz.m3u8",
  },
  {
    title: "Angel One",
    format: "fMP4, separate files, multiple audio tracks",
    uri: "https://storage.googleapis.com/shaka-demo-assets/angel-one-hls/hls.m3u8",
  },
  {
    title: "Tears of Steel",
    format: "fMP4, separate .m4s files",
    uri: "https://test-streams.mux.dev/tos_ismc/main.m3u8",
  },
  {
    title: "Apple BipBop",
    format: "MPEG-TS, multiple audio tracks",
    uri: "https://devstreaming-cdn.apple.com/videos/streaming/examples/img_bipbop_adv_example_ts/master.m3u8",
  },
  {
    title: "Apple BipBop HEVC",
    format: "fMP4, HEVC, byte ranges",
    uri: "https://devstreaming-cdn.apple.com/videos/streaming/examples/bipbop_adv_example_hevc/master.m3u8",
  },
  {
    title: "Tears of Steel",
    format: "MPEG-TS, Unified Streaming",
    uri: "https://demo.unified-streaming.com/k8s/features/stable/video/tears-of-steel/tears-of-steel.ism/.m3u8",
  },
  {
    title: "Deltatre",
    format: "MPEG-TS, ad breaks and query strings",
    uri: "https://test-streams.mux.dev/dai-discontinuity-deltatre/manifest.m3u8",
  },
];
