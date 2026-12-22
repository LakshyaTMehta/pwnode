# pwnode

PipeWire nodes whose ports are streams, added and removed while the node
runs. Shared by commander, stenographer, watcher, cam-hub, tapo-kasa.

**Status:** audio and MIDI 2.0 ports (in and out) and raw-video inputs work.
Video outputs: not yet.

```zig
const node = try pw.Node.start(gpa, .{ .name = "commander" });
defer node.stop();

const mic = try node.audioIn("mic", .{});          // "commander:mic", unlinked
var r: pw.audio.Reader = .init(mic, .{ .rate = 16_000, .chunk = 1600 });
defer r.deinit(gpa);
while (try r.next(io, gpa, &buf, 1000)) { ... }    // error.Closed once removed

const out = try node.audioOut("speaker", .{});
var w: pw.audio.Writer = .init(out, 16_000);
try w.write(io, gpa, samples);

// MIDI 2.0 (UMP); JSON lines ride as SysEx under ID 0x7D
const cmd = try node.midiOut("command", .{});
try pw.midi.Json.send(cmd, .{}, "{\"text\":\"lights on\"}");   // .kind = .sysex8 for raw UTF-8
try cmd.send(pw.midi.ump.noteOn(0, 0, 60, 0xFFFF));

const ctl = try node.midiIn("control", .{});
var lines: pw.midi.Json.Reader = .init(ctl, &buf);
while (try lines.next(io, 1000)) |line| { ... }

// A controller's notes and knobs as JSON lines too, both ways (src/midi/message.zig):
// {"topic":"midi","type":"cc","channel":1,"control":7,"value":64}
var all: pw.midi.Lines = .init(ctl, &buf);           // SysEx lines and messages
try pw.midi.Lines.send(cmd, .{}, line);               // a "topic":"midi" line as that message

node.remove(mic);
```

SysEx7 (the default) survives MIDI 1.0 peers (ALSA, RTP-MIDI); SysEx8 and
MIDI 2.0 resolution only survive UMP all the way. PipeWire doesn't convert UMP
for every peer: its RTP-MIDI sink skips UMP entirely, so an output linked to
one needs `.{ .midi1 = true }` (MIDI 1.0 bytes, each SysEx sent whole). Inputs
take either. Tools: `pwnode-listen` prints what arrives on an input, `pwnode-send`
sends stdin's lines out of an output.

## Freeing

A port's stream is on the heap and counted (`src/life.zig`): the node holds
it until `remove`, each Reader/Writer until `deinit`; the last one frees it.
PipeWire's realtime thread holds nothing: `src/pw/node.c` unpublishes a
removed port and waits out a cycle in progress before PipeWire frees it. If
that wait times out (a cycle stuck >1 s) the stream is leaked on purpose.

## Layout

```
src/root.zig            what an app imports
src/Node.zig            start, audioIn/audioOut, remove, stop
src/life.zig            who holds a stream
src/audio/Ring.zig      samples: one writer, many lock-free readers
src/audio/Stream.zig    an audio port's stream + the realtime callbacks
src/audio/Reader.zig    app side of an input: fixed chunks, app rate
src/audio/Writer.zig    app side of an output: app rate, paced by the graph
src/audio/Resampler.zig from commander, any rate to any rate
src/midi/Ring.zig       packets: one writer, many lock-free readers
src/midi/Stream.zig     a MIDI port's stream + the realtime callbacks
src/midi/Reader.zig     app side of an input
src/midi/ump.zig        UMP packets, MIDI 2.0 notes/controllers
src/midi/sysex.zig      our messages as SysEx7/SysEx8
src/pw/node.{h,c}       the PipeWire side: pw_filter, dynamic ports
src/pw/midi.{h,c}       MIDI ports' control sequences
examples/loopback.zig   live audio test (spikes/loopback.sh)
examples/midi.zig       live MIDI test (spikes/midi.sh)
spikes/                 throwaway experiments
```

## Dev

```
nix develop
zig build test
spikes/loopback.sh 8          # SRC=<port> to pick the source
spikes/midi.sh 4              # direct UMP + a trip through ALSA MIDI 1.0
```
