// Minimal fragmented MP4 for the LG's Chrome 38: small H.264 and AAC fragments.
const u32 = (...v) => { const b = Buffer.alloc(v.length * 4); v.forEach((x, i) => b.writeUInt32BE(x >>> 0, i * 4)); return b; };
const u16 = (...v) => { const b = Buffer.alloc(v.length * 2); v.forEach((x, i) => b.writeUInt16BE(x, i * 2)); return b; };
const box = (type, ...parts) => { const body = Buffer.concat(parts); return Buffer.concat([u32(body.length + 8), Buffer.from(type, "latin1"), body]); };
const matrix = u32(0x10000, 0, 0, 0, 0x10000, 0, 0, 0, 0x40000000);
// Every sample is marked as a sync sample. This LG rejects fragments that do not
// start with one, and plays predicted frames correctly when they claim to be.
const SYNC = 0x02000000;
function init({ timescale, handler, header, entry, w = 0, h = 0, volume = 0 }) {
  return Buffer.concat([
    box("ftyp", Buffer.from("iso5"), u32(512), Buffer.from("iso5iso6mp41")),
    box("moov",
      box("mvhd", u32(0, 0, 0, 1000, 0, 0x10000), u16(0x100, 0), u32(0, 0), matrix, u32(0, 0, 0, 0, 0, 0, 2)),
      box("trak",
        box("tkhd", u32(3, 0, 0, 1, 0, 0, 0, 0), u16(0, 0, volume, 0), matrix, u32(w * 65536, h * 65536)),
        box("mdia",
          box("mdhd", u32(0, 0, 0, timescale, 0), u16(0x55c4, 0)),
          box("hdlr", u32(0, 0), Buffer.from(handler), u32(0, 0, 0), Buffer.from("Mirror\0")),
          box("minf", header,
            box("dinf", box("dref", u32(0, 1), box("url ", u32(1)))),
            box("stbl", box("stsd", u32(0, 1), entry), box("stts", u32(0, 0)), box("stsc", u32(0, 0)), box("stsz", u32(0, 0, 0)), box("stco", u32(0, 0)))))),
      box("mvex", box("trex", u32(0, 1, 1, 0, 0, SYNC)))),
  ]);
}
export const videoInit = (avcC, w = 1920, h = 1080) =>
  init({
    timescale: 60, handler: "vide", w, h,
    header: box("vmhd", u32(1, 0, 0)),
    entry: box("avc1", u16(0, 0, 0, 1), Buffer.alloc(16), u16(w, h), u32(0x480000, 0x480000, 0), u16(1), Buffer.alloc(32), u16(24, 0xffff), box("avcC", avcC)),
  });
export const audioInit = () =>
  init({
    timescale: 48000, handler: "soun", volume: 0x100,
    header: box("smhd", u32(0, 0)),
    entry: box("mp4a", u16(0, 0, 0, 1), u32(0, 0), u16(2, 16, 0, 0), u32(48000 * 65536),
      box("esds", u32(0), Buffer.from([3, 25, 0, 1, 0, 4, 17, 0x40, 0x15, 0, 0, 0, 0, 3, 0, 0, 0, 3, 0, 0, 5, 2, 0x11, 0x90, 6, 1, 2]))),
  });
let sequence = 0;
// One or more consecutive samples of equal duration.
export function fragment(time, duration, ...samples) {
  const table = samples.map((s) => u32(duration, s.length, SYNC));
  const moof = (offset) =>
    box("moof", box("mfhd", u32(0, sequence)),
      box("traf", box("tfhd", u32(0x020000, 1)), box("tfdt", u32(0, time)),
        box("trun", u32(0x701, samples.length, offset), ...table)));
  sequence++;
  return Buffer.concat([moof(moof(0).length + 8), box("mdat", ...samples)]);
}
