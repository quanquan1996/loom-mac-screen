import Foundation

// What goes over the connection, both ways: one byte of type, four of length
// (big-endian), then the payload.
//
//   screen → viewer
//     1 config   JSON {codec, width, height}: before every keyframe
//     2 frame    1 byte flags (1 = keyframe), 8 bytes pts in µs, H.264 Annex B
//     3 error    JSON {message}: why there is no picture
//     4 clipboard JSON {text}: what was just copied on the Mac
//     5 displays JSON {displays: [{id, name, width, height, current}]}:
//                the Mac's displays (points), when a viewer comes and when
//                the one shown changes
//   viewer → screen
//     10 input     JSON, see Input.swift
//     11 keyframe  empty: the viewer has lost its place
//     12 settings  JSON {line?, width?, height?}: line "lan" (the Mac's
//                  own network: its pixels, from 12 Mbit/s),
//                  "wan" (across the internet or a TURN relay: its pixels,
//                  from 3 Mbit/s), or "narrow" (round by the Loom, and the
//                  default: a pixel a point, 1.5 Mbit/s), see Capture.Line;
//                  `narrow: false` from viewers before it means "lan";
//                  width and height, the viewer's pixels, which a virtual
//                  display (lid shut) is laid out at 1.5 a point
//                  `display`: which to show: a display's id from the list;
//                  "own", a screen made for this viewer, `width`×`height`
//                  points at 2×, beside the Mac's others and gone a while
//                  after it leaves; absent, the main one as before
//     13 clipboard JSON {text}: the viewer's clipboard, for the Mac's
//     14 ack       8 bytes: the pts of a frame that has just arrived. How long
//                  that took says how much is queued on the way; viewers
//                  from before it are paced by the socket alone
//     15 phone     empty: this viewer wants the phone's desktop (Desk.swift),
//                  a process of its own; the connection is passed on to it
//     16 ask       JSON, to the phone's desktop
//   and from it
//     6 desk       JSON; the first, {t:"hello"}, says it is the one talking
enum Wire {
    static let config: UInt8 = 1
    static let frame: UInt8 = 2
    static let error: UInt8 = 3
    static let clipboard: UInt8 = 4
    static let displays: UInt8 = 5
    static let desk: UInt8 = 6
    static let input: UInt8 = 10
    static let keyframe: UInt8 = 11
    static let settings: UInt8 = 12
    static let paste: UInt8 = 13
    static let ack: UInt8 = 14
    static let phone: UInt8 = 15
    static let ask: UInt8 = 16

    // A viewer sends a few hundred bytes at a time, or a clipboard's text;
    // anything near this is neither.
    static let maxIncoming = 1 << 20

    static func message(_ type: UInt8, _ payload: Data) -> Data {
        var out = Data(capacity: 5 + payload.count)
        out.append(type)
        withUnsafeBytes(of: UInt32(payload.count).bigEndian) { out.append(contentsOf: $0) }
        out.append(payload)
        return out
    }

    static func json(_ type: UInt8, _ object: [String: Any]) -> Data {
        message(type, (try? JSONSerialization.data(withJSONObject: object)) ?? Data())
    }
}
