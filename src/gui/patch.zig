//! The patch display: what the display window shows in place of the panels when the source
//! is a 1401 with a test pulse (`[ced1401.test_pulse]` in the config). The first piece of
//! patch-clamp work in dimna: sealing onto a cell.
//!
//! Left, three panels over one another:
//!   - the current the pulse draws: the mean of the last `sweeps_shown` pulses, bright,
//!     over the newest few of them, dim and the dimmer the older (how many: `overlay`),
//!     over one period that begins a quarter period before the step; the step is washed
//!     as dimna washes a pulse; the levels before and during the step are marked;
//!   - the command, as the command channel reads it, in mV at the cell;
//!   - the resistance of the last 90 s on a logarithmic scale, one point for every
//!     measurement (every `average` pulses), with the notes as the panels draw notes.
//! Over the three panels, on either screen, a band that is never folded or hidden: the
//! holding current, large, and beside it the holding potential as the amplifier has it
//! (`drawHold`).
//! Right, a column that is always there, with the Cell section: bath | seal | whole cell,
//! the numbers of that stage, and the test pulse's controls; under them the notes, when
//! Notes is open. Along the top two rows across the whole display:
//!   - "dimna", the instruments this run acquires from or drives (`Options.title`, and
//!     what `addInstrument` appended), and at the right "Stop output" (F12);
//!   - Record or Stop recording with the recording's state beside it, and at the right
//!     Notes, which opens and closes the notes in the column.
//! Neither row is a second way of recording or of writing notes. The recording's state
//! is the control window's (`control.RecStatus`, given each turn in `rec`); a press of
//! Record is the control window's edit, taken by main.zig with its own (`takeEdit`); the
//! notes are `notes.zig`'s, drawn by the control window's `notesBody`.
//!
//! The numbers are `testpulse.zig`'s, of the mean of `average` pulses; see there for what
//! they are and where they fail. A number that could not be measured is a dash, never the
//! last one that could.
//!
//! bath, seal and whole cell are the experimenter's word for where the pipette is: nothing
//! here detects it. A press chooses the numbers shown large (bath: the pipette's
//! resistance; seal: the seal's; whole cell: access resistance, membrane resistance (the
//! total less the access) and capacitance) and writes a note with the value of that moment, as a typed note is
//! written.
//!
//! What changes an output:
//!   - F12, anywhere, also while a note is being typed: stops the test pulse (DAC 0 to
//!     0 V). It can only stop.
//!   - the off | on buttons and the two steppers, by the mouse;
//!   - the keys p ([ ] - =), only while the pointer is over the Cell column, which then
//!     has the blue bar that marks where keys go (as a panel has). While a note is typed
//!     no key reaches here at all (`Notes.handle` takes them first; main.zig).
//! How many pulses are overlaid (the third stepper; , and . with the others' focus) changes
//! what is drawn and nothing else: no output, and no number.
//!
//! The Amplifier section, under the Cell: the MultiClamp 700B as it was last read
//! (multiclamp_poll.zig), when the config has a `[multiclamp]` table. It shows and
//! changes nothing: there is no button or key in it but its heading, which folds it to
//! one line. Where the config's scales are not the amplifier's, it says so in a line
//! that stays when it is folded; nothing is rescaled.
//!
//! This file draws and keeps state; it sends nothing. What it wants done is taken from it
//! each turn by main.zig: `takeRequest` (to the acquisition thread, which alone talks to
//! the 1401), `takeNote` and `takeNoteOpen` (to the notes), and `takeEdit` (Record and
//! the presets: handled as the control window's edits are).

const std = @import("std");
const dimna = @import("dimna");
const font = @import("font.zig");
const theme = @import("theme.zig");
const ui_mod = @import("ui.zig");
const notes_mod = @import("notes.zig");
const control = @import("control.zig");
const session = @import("session.zig");
const i18n = @import("i18n.zig");
const timezoom = @import("timezoom.zig");
const view_history = @import("view_history.zig");
const alarmBarHeight = @import("display.zig").alarmBarHeight;
const Input = @import("window.zig").Input;
const testpulse = dimna.testpulse;
const protocol = dimna.protocol;
const mc = dimna.multiclamp;
const mc_poll = dimna.multiclamp_poll;
const m8_panel = @import("master8_panel.zig");
const Colour = font.Colour;
const log = std.log.scoped(.patch);

pub const Stage = enum { bath, seal, whole_cell };

/// Pulses kept for the current's panel: their mean is the bright trace.
pub const sweeps_shown = 16;
/// How many of them can be drawn under the mean, the newest ones: what the overlay's
/// stepper goes through. 0 is the mean alone.
pub const overlay_choices = [_]usize{ 0, 1, 2, 4, 8, 16 };
/// The newest overlaid pulse's alpha and the oldest's; those between fall from one to the
/// other by the same ratio each, however many are overlaid.
const overlay_alpha_newest = 90.0;
const overlay_alpha_oldest = 6.0;

/// How many pulses are overlaid when none has been chosen: a long step's pulses lie
/// thicker over one another (each is as many columns of noise as a short one's), so
/// fewer of them. 16 up to 20 ms, 8 up to 50 ms, 4 above.
pub fn overlayDefault(duration_ms: f64) usize {
    return if (duration_ms <= 20) 16 else if (duration_ms <= 50) 8 else 4;
}

/// The alpha of overlaid pulse `age` (0 the newest) of `count`: 90 for the newest, 6 for
/// the oldest, the same ratio from each to the next (16 of them: 90, 75, 63, 52, 44 ...
/// 9, 7, 6, which add up to 513 where 16 at the 70 they all had were 1120). One alone is
/// the newest. No two of a count have the same alpha.
pub fn overlayAlpha(age: usize, count: usize) u8 {
    if (count < 2 or age == 0) return overlay_alpha_newest;
    const f = @as(f64, @floatFromInt(@min(age, count - 1))) / @as(f64, @floatFromInt(count - 1));
    return @intFromFloat(@round(overlay_alpha_newest * std.math.pow(f64, overlay_alpha_oldest / overlay_alpha_newest, f)));
}
/// The resistance strip's span.
pub const history_s = 90.0;
/// The step's durations the stepper offers, ms (those the 1401 can play at this rate).
const durations_ms = testpulse.durations_ms;
/// The resistance strip's scale, as log10 of megohms: 0.5 megohm to 20 gigohms.
const log_lo = -0.30103;
const log_hi = 4.30103;

pub const Options = struct {
    sample_rate: f64,
    /// Channels in a frame, and which carry the current and the command.
    channels: usize,
    current_index: usize,
    command_index: usize,
    pa_per_count: f64,
    /// mV at the cell for one count of the command channel.
    mv_per_count: f64,
    command_mv_per_v: f64,
    dac_limit_mv: u32,
    /// The pulse as the run starts it: the step in mV at the cell, and one period in ms.
    amplitude_mv: f64,
    period_ms: f64,
    average: usize = 25,
    edge_offset: f64 = 0,
    /// Volts at the ADC for one count: what `pa_per_count` and `mv_per_count` are made
    /// from when the scales follow the amplifier (`setScales`). 0: they never change.
    adc_v_per_bit: f64 = 0,
    /// The samples the 1401 plays over and over (`CedSource.region_len`): a period can be
    /// changed to only if it divides them. 0: any that can be played.
    region_samples: usize = 0,
    current_name: []const u8 = "Im",
    command_name: []const u8 = "Command",
    /// For the top row: the instrument that is acquired from, as it was identified, and
    /// its rate ("Power1401 20 kHz"; `fmtRate`). Others are appended by `addInstrument`.
    title: []const u8 = "",
    /// The protocols folder (`protocol.zig`), with its `~` already replaced; "": none can
    /// be found. It is read with `io` and never written; without `io` nothing is read.
    protocol_dir: []const u8 = "",
    io: ?std.Io = null,
};

/// What the panels on the left show: the test pulse (sealing), or a protocol's sweeps.
pub const Screen = enum { sealing, steps };

/// The most sweeps drawn dim under the highlighted one (of more, every so-manyth).
pub const dim_sweeps_shown = 32;
/// With the sweeps' time this close (pixels from one sample to the next) every sample
/// has a dot.
pub const dot_spacing_px = 6;

/// The instruments the top row can name after the first.
pub const max_instruments = 4;
/// Between two instruments in the top row.
const instrument_separator = " \u{B7} ";
const stop_label = "Stop output   F12";

/// A sampling rate as the top row writes it: "20 kHz", "12.5 kHz", "500 Hz"; a rate that
/// is not a round number of Hz to two decimals at most ("19.23 kHz").
pub fn fmtRate(buf: []u8, hz: f64) []const u8 {
    const khz = hz >= 1000;
    const v = @round((if (khz) hz / 1000 else hz) * 100) / 100;
    return std.fmt.bufPrint(buf, "{d} {s}", .{ v, if (khz) "kHz" else "Hz" }) catch "";
}

pub const help_title = "Keys of the patch display";
/// Each key and what it does, as `?` shows them.
pub const help_keys = [_][2][]const u8{
    .{ "F12", "stop all output, test pulse or protocol: DAC 0 to 0 V at once (anywhere, also while typing a note)" },
    .{ "keypad 7", "bath: the pipette's resistance large, and a note \"in bath ...\"" },
    .{ "keypad 8", "seal: the seal's resistance large, and a note \"on the cell\"" },
    .{ "keypad 9", "whole cell: Ra, Rm, Cm large, and a note \"whole cell Ra ...\"" },
    .{ "", "(the keypad's keys, with NumLock on or off; not the digits above the letters)" },
    .{ "p", "test pulse off / on                  } only with the pointer over" },
    .{ "[  ]", "amplitude down / up 1 mV (+ and -)   } the Cell column (the blue" },
    .{ "-  =", "the step's duration down / up        } bar along its top)" },
    .{ ",  .", "fewer / more pulses drawn under their mean (0 to 16; display only)" },
    .{ "u  Shift+u", "with a protocol's sweeps shown: the view before / after, of the last 16 (time and pA; a run of wheel clicks or arrows is one)" },
    .{ "right drag", "over the sweeps' current: a box, which becomes what is shown, in time and in pA (over the command: in time only)" },
    .{ "n", "Run the Protocol section's protocol with the values shown there (pointer anywhere; nothing while Run is off)" },
    .{ "m", "Stop the protocol that is playing (pointer anywhere)" },
    .{ "", "(the protocol's values: - and + or the wheel, Shift for larger steps; a press on a number types it, Enter takes it, Esc leaves it)" },
    .{ ",  .", "with a protocol's sweeps shown: the sweep before / after is the bright one (pointer anywhere)" },
    .{ "", "(a protocol is run and stopped by the buttons of the Protocol section: it has no key but F12)" },
    .{ "wheel", "over the current: its scale (the sweeps': about the pointer's height)" },
    .{ "drag", "with a protocol's sweeps shown: across the current or the command, the time marked fills the panels" },
    .{ "Alt+wheel", "the sweeps' time: closer or further about the pointer (as the time base elsewhere)" },
    .{ "sideways scroll", "the sweeps' time: earlier or later, when closer (also Ctrl+Shift+wheel)" },
    .{ "w  o  t", "the sweeps' time: the whole sweep, the step's onset, its end and the tails (Backspace: the whole)" },
    .{ "middle drag", "the sweeps: take hold of them and move them, in time and in pA (also Shift+drag)" },
    .{ "arrows", "the sweeps: up / down a division of pA, left / right a tenth of the time shown" },
    .{ "a  f", "the sweeps' current scale: all of every sweep again / fitted once to what is shown of the bright sweep" },
    .{ "/", "type a note (Enter or \\ saves, Esc drops it, Tab keeps it as a draft)" },
    .{ "`", "stamp the first draft note" },
    .{ "1 - 9", "stamp a preset note (the digits above the letters)" },
    .{ "", "(Record has no key: the button in the second row, or the control window's)" },
    .{ "", "(the Amplifier section only shows what the MultiClamp is set to: dimna reads it and sets nothing; its heading folds it)" },
    .{ "?", "these keys" },
    .{ "Ctrl+Q or Esc", "quit (while recording: asks first)" },
};

const Point = struct { sample: i64, mohm: f32 };

/// A box of the last frame drawn, for the pointer (x, y, w, h).
pub const Box = [4]f32;

pub const Fold = enum { auto, open, closed };

/// What the column gives up, in this order, when it is longer than the window: the
/// amplifier's settings (its one line stays), the
/// reminders of keys beside its buttons (the key summary has them), the times before
/// and after the step among the protocol's values (the file's are played), the plot of
/// the family (its slope stays), then the section the screen shown needs least (the
/// Cell's numbers and pulse controls under the sweeps, the protocol's values under the
/// test pulse), then the other. A section opened or closed by its heading stays so.
const ColumnPart = enum { amp, hints, prepost, amp_line, plot, cell, values, long_warnings, amp_details, amp_open };
/// The most `auto_level` can be: everything that gives way has.
const auto_levels = 10;
const field_count = std.enums.values(protocol.Field).len;

/// Where the holding current shown was measured: before the test pulse's step, by the
/// resistance's own measurement (`testpulse.Result.holding_pa`) or, until there is one,
/// on the pulses kept for the panel; over the last half second with nothing playing;
/// before the step of a protocol's sweep.
pub const HoldSource = enum { pulse, pulse_kept, rest, sweep };

/// The current channel's mean while the command rests.
pub const Hold = struct {
    /// In pA at the scale in force when it was measured.
    pa: f64,
    /// That scale, pA for a volt at the ADC, so that the mean can be read in other
    /// units when the amplifier's primary output is not a current. 0: not known.
    pa_per_v: f64 = 0,
    source: HoldSource,
    /// How many pulses, or tenths of a second, it is the mean of; or which sweep (from 0).
    of: usize = 0,
};

/// With nothing playing the holding current is the mean of this many blocks, each a
/// tenth of a second: a whole number of cycles of 50 Hz and of 60 Hz mains, so hum
/// adds nothing to it. Half a second in all.
pub const rest_blocks = 5;
pub const rest_block_s = 0.1;
/// Samples passed over when the command comes to rest, in seconds.
const rest_skip_s = 0.02;

/// The blocks of the current channel while nothing plays (`Patch.holdAtRest`).
const Rest = struct {
    sum: i64 = 0,
    n: usize = 0,
    /// The last blocks' means, in ADC counts; `count` of them, the oldest at `head`.
    means: [rest_blocks]f64 = undefined,
    count: usize = 0,
    head: usize = 0,
    /// Blocks since the command came to rest, and samples still to pass over.
    total: usize = 0,
    skip: usize = 0,
};

/// How far the amplifier's meter may be from its holding, in mV, before the band says
/// so: 3 mV and 2 % (on the model cell the meter read 1.5 % under the holding, 1.3 mV
/// at -90 mV), and for how long, in seconds (the meter and the holding are read at
/// different moments of a round of about a second).
fn holdMeterTolerance(holding_mv: f64) f64 {
    return 3 + 0.02 * @abs(holding_mv);
}
const hold_meter_s = 3.0;

/// The band's figure: how many of its last values are kept to judge their spread
/// (8 s with the pulse on), and how many times that spread the median of the last
/// three must be from the figure before it moves (`Patch.holdNumber`).
const hold_recent_n = 16;
const hold_band_spreads = 3.0;
/// A newest mean this many spreads from the figure is taken at once, not the median.
const hold_jump_spreads = 6.0;

/// What is known of the amplifier's holding while a family was played.
pub const FamilyHold = union(enum) {
    /// Not known when the run began: no amplifier, not answering, not in voltage clamp,
    /// or the scale of its holding not read.
    unknown,
    /// The holding from the first sweep to the last, in mV.
    known: f64,
    /// It was seen to change while the family played, or within `family_hold_after_s`
    /// of its end with the read before that still before the end.
    changed: struct {
        from: f64,
        to: f64,
        /// 0: seen while it played. Else seen at a read so many seconds after its end:
        /// the change was made in the run or in those seconds after it.
        after_s: f64 = 0,
    },
    /// The amplifier stopped answering, or left voltage clamp, while the family played.
    lost,
};
/// For so long after a family ends a change of the holding seen may have been made
/// while it played: the amplifier is read about once a second, and its change seen up
/// to two seconds late. A change seen after the end is put on the family only when the
/// read before it, which still had the old holding, was before the end (by the samples
/// fed at each read); one dimna set itself is never (it sets no holding while a
/// family plays).
const family_hold_after_s = 2.5;

/// A protocol's values as changed in the window: the file they belong to, the values,
/// and the file's own when the first of them was changed.
pub const ProtoEdit = struct {
    file_buf: [96]u8 = undefined,
    file_len: usize = 0,
    working: protocol.Protocol = .{},
    base: protocol.Protocol = .{},

    fn file(self: *const ProtoEdit) []const u8 {
        return self.file_buf[0..self.file_len];
    }
};

pub const Patch = struct {
    gpa: std.mem.Allocator,
    /// The options, but for the three texts, which are kept in `name_buf` (the layout
    /// they come from is made anew on a restart).
    o: Options,
    name_buf: [3][96]u8 = undefined,
    name_len: [3]usize = @splat(0),
    /// The instruments named in the top row after the first (`addInstrument`).
    instrument_buf: [max_instruments][48]u8 = undefined,
    instrument_len: [max_instruments]usize = @splat(0),
    num_instruments: usize = 0,

    /// The recording as the control window shows it: given by main.zig every turn
    /// (`Recording.statusNow`). The second row says this and nothing of its own.
    rec: control.RecStatus = .{},
    /// What was pressed in the second row and in the notes, until main.zig takes it.
    record_ask: ?bool = null,
    preset_ask: ?u8 = null,
    note_open_ask: bool = false,
    /// The notes are shown in the column (the second row's Notes).
    notes_open: bool = false,

    stage: Stage = .bath,
    /// The pulse as wanted: on or off, the step, and how long it lasts (half a period).
    /// Off when dimna starts: nothing goes out until it is switched on here.
    on: bool = false,
    /// Stopped outright (F12): switching on again starts the sampling again.
    killed: bool = false,
    /// Requests handed to the acquisition thread, and how many of them the 1401's source
    /// says it has dealt with (`applied`). While they differ, and until the samples fed
    /// have passed `clean_from` (about where the last change took effect), what is
    /// measured may be part one pulse and part another: it is not shown.
    sent: u32 = 0,
    seen: u32 = 0,
    clean_from: i64 = 0,
    settling: bool = false,
    /// The sample at which the 1401's periods count from (the first of its sampling),
    /// and how many samples later a step shows on the command channel.
    origin: i64 = 0,
    lag: i64 = 1,
    amplitude_mv: f64,
    duration_ms: f64,
    /// How many pulses are drawn under their mean, once chosen here; until then (null) as
    /// many as suit the step's duration (`overlayDefault`). Kept for the session, through
    /// changes of the duration; not saved.
    overlay: ?usize = null,
    /// For the acquisition thread and the notes; taken by main.zig each turn.
    request: ?dimna.types.PulseCommand = null,
    note_buf: [notes_mod.max_text]u8 = undefined,
    note_len: usize = 0,

    /// Samples in a period, and how many of them come before the step in a sweep.
    period: usize,
    pre: usize,
    meter: testpulse.Meter,
    /// Frames waiting to be cut into sweeps: `len` of them, the first being sample
    /// `buf_first`.
    buf_cur: []i16,
    buf_cmd: []i16,
    len: usize = 0,
    buf_first: i64 = 0,
    /// The sample after the last one fed.
    next: i64 = 0,
    /// The last `sweeps_shown` pulses' current (pA), one period each, the oldest at
    /// `sweep_head`; their mean; and the newest pulse's command (mV).
    sweeps: []f32,
    sweep_head: usize = 0,
    sweep_count: usize = 0,
    mean: []f32,
    command: []f32,

    /// The holding current: the current channel's mean while the command rests, as
    /// last measured (`HoldSource`). Null before the first, and after a change of the
    /// current's scale or a new run of sampling.
    hold: ?Hold = null,
    rest: Rest = .{},
    /// Pulses cut since the test pulse was last off, and the sweeps of the family whose
    /// time before the step has been looked at.
    pulses_on: usize = 0,
    hold_sweeps_seen: usize = 0,
    /// The number on the screen: it moves only when the mean is more than three
    /// quarters of its last digit from it, so that it does not flicker between two.
    hold_drawn: ?f64 = null,
    hold_drawn_unit: [24]u8 = undefined,
    hold_drawn_unit_len: usize = 0,
    /// The last holding currents measured (pA), the newest last, for steadying the
    /// band's figure (`setHold`, `holdNumber`).
    hold_recent: [hold_recent_n]f64 = undefined,
    hold_recent_len: usize = 0,
    /// The band's figure as last drawn, when it is the holding current in pA: the
    /// Cell's "holding current" says the same.
    hold_text_buf: [24]u8 = undefined,
    hold_text_len: usize = 0,
    /// The band as last drawn, and its large number.
    hold_box: Box = @splat(0),
    hold_number_box: Box = @splat(0),
    /// The sample from which the amplifier's meter has been away from its holding, at
    /// rest; whether the band says so; and whether the log has.
    hold_differs_since: ?i64 = null,
    hold_differs: bool = false,
    hold_logged: bool = false,
    /// The amplifier's holding while the family shown was played (`FamilyHold`).
    family_hold: FamilyHold = .unknown,
    /// The sample fed when a fresh read of the amplifier last had the family's
    /// holding; and the family's holding is settled (a change after it was seen).
    family_hold_seen_at: i64 = 0,
    family_hold_done: bool = false,
    /// The amplifier's count of reads and of dimna's sets in the last snapshot.
    amp_reads_seen: u32 = 0,
    amp_sets_seen: u32 = 0,

    /// The last measurement; null before the first.
    result: ?testpulse.Result = null,
    windows: u64 = 0,
    /// The resistance while the stage was the bath: the pipette's.
    pipette_mohm: ?f64 = null,
    history: [512]Point = undefined,
    history_head: usize = 0,
    history_len: usize = 0,

    /// The current panel's scale: half its height in pA as 1-2-5 step `scale_step` (0 is
    /// 1 pA), found from the measurements, and the wheel's steps on top of it.
    scale_step: i32 = 5,
    zoom: i32 = 0,
    centre_pa: f64 = 0,

    /// The most columns (or joined points) a single pulse is drawn in, this frame.
    sweep_cols: usize = 512,

    /// The pointer in pixels, a press of the left button not yet acted on, and the wheel.
    mouse: [2]f32 = .{ -1, -1 },
    click: bool = false,
    wheel: f32 = 0,
    /// Where the last frame put things.
    cell_box: Box = @splat(0),
    current_box: Box = @splat(0),
    stop_box: Box = @splat(0),
    /// Record or Stop recording (nothing while a recording is being finished), Notes,
    /// the button that opens a note (nothing while the notes are closed), and where the
    /// second row's text ended.
    record_box: Box = @splat(0),
    notes_box: Box = @splat(0),
    note_open_box: Box = @splat(0),
    row_text_end: f32 = 0,
    stage_boxes: [3]Box = @splat(@splat(0)),
    off_box: Box = @splat(0),
    on_box: Box = @splat(0),
    /// Each measurement is written to the log (DIMNA_PATCH_LOG).
    log_windows: bool = false,

    // ---- Protocols (protocol.zig) ----
    io: ?std.Io = null,
    dir_buf: [600]u8 = undefined,
    dir_len: usize = 0,
    /// The protocol files found in the folder, as last read (`rescan`), and the one chosen.
    library: *protocol.Library,
    chosen: usize = 0,
    view: Screen = .sealing,
    /// The last run as the 1401's source tells of it (`protocolStatus`).
    proto: protocol.Status = .{},
    /// For the acquisition thread; taken by main.zig each turn.
    proto_ask: ?dimna.types.ProtocolCommand = null,
    /// Run was pressed, and the source has not yet said what came of it.
    proto_waiting: bool = false,
    /// Why the last press of Run played nothing (a level beyond the limit, a file with
    /// a mistake), until another protocol is chosen or one runs.
    proto_message: protocol.Message = .{},
    /// The run was begun while nothing was recorded.
    not_recording: bool = false,
    /// The test pulse was on when the run was asked for: it is off now.
    pulse_was_on: bool = false,
    /// The sweeps of the last run, and the protocol they are of.
    family: ?protocol.Family = null,
    family_run: u32 = 0,
    family_p: protocol.Protocol = .{},
    /// What the run asked for was played from: a `segments` protocol's holding, and the
    /// seed of its order (`protocol.Request`).
    family_from_mv: f64 = 0,
    family_seed: u64 = 0,
    /// Run was pressed on a segments protocol whose holding is not the amplifier's: which
    /// protocol, at which holding. Run again with both the same plays it from that one.
    hold_mismatch: ?struct { chosen: usize, holding_mv: f64 } = null,
    /// The sweep drawn bright, once chosen with , and . ; null: the newest.
    highlight: ?usize = null,
    /// The sweeps' current scale once the owner has set it (the wheel, a grab, the
    /// keys, `fit`): the value at the middle of the panel in pA, and half its height as
    /// a 1-2-5 step (`stepValue`). Null: every sample of every sweep fits, as at first.
    steps_y: ?StepsY = null,
    /// The sweeps' current plot as last drawn: its top and bottom in pixels, and its
    /// scale.
    steps_plot: struct { top: f32 = 0, bottom: f32 = 0, centre: f64 = 0, step: i32 = 0 } = .{},
    /// A grab of the sweeps (the middle button, or Shift and the left): where the
    /// pointer was last, in pixels.
    grab: ?[2]f32 = null,
    /// The right button, and the box it draws on the sweeps: where it went down, and
    /// whether that was over the current (else the command: time only).
    right_down: bool = false,
    right_click: bool = false,
    box: ?struct { from: [2]f32, on_current: bool } = null,
    /// The last views of the sweeps (u, Shift+u), the view the last frame saw, whether
    /// the change since was made at once (not one of a run), and the time now.
    views: view_history.History(SweepView) = .{},
    view_seen: SweepView = .{},
    view_discrete: bool = false,
    clock_ms: i64 = 0,
    middle_down: bool = false,
    middle_click: bool = false,
    shift_click: bool = false,
    /// all, fit: the buttons of the Protocol section for the current's scale.
    y_boxes: [2]Box = @splat(@splat(0)),
    /// The part of the sweeps' time that is shown (timezoom.zig), for both panels.
    time: timezoom.TimeZoom = .{},
    /// The left button is held; and the wheel that is the time's (Alt: closer and
    /// further; sideways or Ctrl+Shift: along), in the compositor's units.
    left_down: bool = false,
    time_wheel: f32 = 0,
    pan_wheel: f32 = 0,
    pinch: f32 = 1,
    /// whole, onset, offset: the buttons of the Protocol section.
    time_boxes: [3]Box = @splat(@splat(0)),
    /// The sweeps' two panels as last drawn, and what was drawn of the bright sweep
    /// (for the tests: samples from and to, the pixels between two, whether each has
    /// its dot).
    steps_boxes: [2]Box = @splat(@splat(0)),
    drawn: struct { from: usize = 0, to: usize = 0, px_per_sample: f32 = 0, joined: bool = false, dots: bool = false } = .{},
    /// One sweep in pA or mV, for drawing.
    scratch: []f32 = &.{},
    /// A protocol's values as they were changed in the window, by the file they belong
    /// to: kept for the session, never written anywhere.
    edits: [protocol.max_entries]ProtoEdit = undefined,
    n_edits: usize = 0,
    /// The value being typed, and what was typed of it so far.
    typing: ?protocol.Field = null,
    typed_buf: [12]u8 = undefined,
    typed_len: usize = 0,
    value_boxes: [field_count]Box = @splat(@splat(0)),
    /// Shift is held (a stepper's larger step).
    shift_held: bool = false,
    /// The sections of the column that fold: the Cell's read-outs, the protocol's
    /// values, the plot of the family. `auto`: open where there is room and use for it.
    cell_fold: Fold = .auto,
    values_fold: Fold = .auto,
    iv_fold: Fold = .auto,
    amp_fold: Fold = .auto,
    /// The amplifier as it was last read, and what the config says of its signals
    /// (`setAmplifier`, every turn). `link` .off: the config has no [multiclamp] table.
    amp: mc_poll.Snapshot = .{},
    amp_expect: mc_poll.Expect = .{},
    /// The amplifier's settings were drawn in the last frame, and where its heading was.
    amp_shown: bool = false,
    amp_heading_box: Box = @splat(0),
    /// Through which the amplifier is asked its mode at Run and at pulse on, and a
    /// setting is set at Apply (main.zig gives it). Null: nothing is asked or set.
    amp_gate: ?*mc_poll.Poller = null,
    /// A script may set the amplifier: it is the imitated one, or the run is the rig's
    /// check (main.zig).
    amp_script_ok: bool = false,
    /// A script's set went otherwise than asked: it sets nothing more.
    amp_script_stopped: bool = false,
    /// The value stepped or typed to, not yet sent. One at a time.
    amp_pending: ?mc.Setting = null,
    /// The pending value as the last frame drew its "was, will be" line, inside the
    /// window; null: no such line was drawn. Enter sends only the value drawn so
    /// (`ampApply`): a change is never sent that was not on the screen.
    amp_pending_drawn: ?mc.Setting = null,
    /// A value was stepped, typed or pending here since the last Run: an Amplifier
    /// section left to fold itself keeps what can be set, and the pending line, before
    /// the rest of the column (`amp_kept`).
    amp_in_use: bool = false,
    amp_typing: bool = false,
    amp_typed_buf: [8]u8 = undefined,
    amp_typed_len: usize = 0,
    /// What came of the last Apply, or why a step was refused.
    amp_message_buf: [300]u8 = undefined,
    amp_message_len: usize = 0,
    amp_message_bad: bool = false,
    /// The Master-8 section, under the Amplifier (master8_panel.zig): main.zig gives it
    /// the config's table, the poller and each snapshot.
    stim: m8_panel.Panel = .{},
    /// The - and + of holding, gain, filter and command; the holding's value; Apply
    /// and discard. Zero where not drawn.
    amp_boxes: [4][2]Box = @splat(@splat(@splat(0))),
    amp_value_box: Box = @splat(0),
    amp_apply_box: Box = @splat(0),
    amp_discard_box: Box = @splat(0),
    /// The amplifier does not answer, and the scales are the last it said.
    scales_stale: bool = false,
    /// Which scales are the amplifier's word: the current's, the command's.
    scales_from_amp: [2]bool = .{ false, false },
    scale_changes: u32 = 0,
    /// Why the pulse is off though it was asked for, or was stopped.
    pulse_note_buf: [300]u8 = undefined,
    pulse_note_len: usize = 0,
    /// What the last frame showed of them, and where their headings and the values'
    /// buttons were (minus, plus; nothing when not drawn).
    cell_shown: bool = true,
    values_shown: bool = false,
    prepost_shown: bool = false,
    plot_shown: bool = false,
    cell_heading_box: Box = @splat(0),
    values_box: Box = @splat(0),
    iv_box: Box = @splat(0),
    revert_box: Box = @splat(0),
    field_boxes: [field_count][2]Box = @splat(@splat(@splat(0))),
    /// The height of the frame being drawn, and where the column's last row ended.
    frame_h: f32 = 0,
    column_end: f32 = 0,
    /// How much of the column gives way in this frame so that all of it is in the
    /// window (`fold_order`): 0, nothing.
    auto_level: u8 = 0,
    run_box: Box = @splat(0),
    proto_stop_box: Box = @splat(0),
    reload_box: Box = @splat(0),
    view_boxes: [2]Box = @splat(@splat(0)),

    pub fn init(gpa: std.mem.Allocator, options: Options) !Patch {
        const o = options;
        const period: usize = @intFromFloat(@round(o.period_ms / 1000 * o.sample_rate));
        if (period < 64 or period % 2 != 0) return error.BadTestPulse;
        var self: Patch = .{
            .gpa = gpa,
            .o = o,
            .amplitude_mv = o.amplitude_mv,
            .duration_ms = o.period_ms / 2,
            .period = period,
            .pre = period / 4,
            .meter = undefined,
            .buf_cur = &.{},
            .buf_cmd = &.{},
            .sweeps = &.{},
            .mean = &.{},
            .command = &.{},
            .library = undefined,
            .io = o.io,
        };
        self.dir_len = @min(o.protocol_dir.len, self.dir_buf.len);
        @memcpy(self.dir_buf[0..self.dir_len], o.protocol_dir[0..self.dir_len]);
        self.o.protocol_dir = "";
        self.library = try gpa.create(protocol.Library);
        errdefer gpa.destroy(self.library);
        self.library.* = .{};
        self.library.missing = true;
        self.rescan();
        for ([_][]const u8{ o.current_name, o.command_name, o.title }, &self.name_buf, &self.name_len) |name, *buf, *len| {
            len.* = @min(name.len, buf.len);
            @memcpy(buf[0..len.*], name[0..len.*]);
        }
        self.o.current_name = "";
        self.o.command_name = "";
        self.o.title = "";
        self.meter = try self.makeMeter(period);
        errdefer self.meter.deinit(gpa);
        try self.makeBuffers(period);
        return self;
    }

    /// One more instrument for the top row, after those already there: its name as this
    /// build really talks to it. Cut to 48 bytes; dropped beyond `max_instruments`.
    pub fn addInstrument(self: *Patch, name: []const u8) void {
        if (self.num_instruments == max_instruments or name.len == 0) return;
        const cut = notes_mod.prefix(name, self.instrument_buf[0].len);
        @memcpy(self.instrument_buf[self.num_instruments][0..cut.len], cut);
        self.instrument_len[self.num_instruments] = cut.len;
        self.num_instruments += 1;
    }

    // ---- The amplifier: what dimna may set, and what it refuses to play ----

    /// The four settings of the amplifier that can be changed here.
    pub const AmpField = enum { holding, gain, filter, command };

    fn ampSay(self: *Patch, bad: bool, comptime fmt: []const u8, args: anytype) void {
        var w: std.Io.Writer = .fixed(&self.amp_message_buf);
        w.print(fmt, args) catch {};
        self.amp_message_len = w.buffered().len;
        self.amp_message_bad = bad;
    }

    /// The setting as the amplifier last said it is.
    fn ampCurrent(self: *const Patch, which: AmpField) ?mc.Setting {
        const s = &self.amp.state;
        if (!self.amp.has_state) return null;
        return switch (which) {
            .holding => .{ .holding_mv = @round((s.holding() orelse return null) * 100) / 100 },
            .gain => .{ .primary_gain = s.primaryGain() orelse return null },
            .filter => .{ .primary_filter_hz = mc.besselHz(s.code(.primary_filter) orelse return null) orelse return null },
            .command => blk: {
                const c = s.code(.command_sensitivity) orelse return null;
                break :blk if (c >= 0 and c <= 2) .{ .command_index = @intCast(c) } else null;
            },
        };
    }

    fn ampFieldOf(s: mc.Setting) AmpField {
        return switch (s) {
            .holding_mv => .holding,
            .primary_gain => .gain,
            .primary_filter_hz => .filter,
            .command_index => .command,
        };
    }

    /// Why `which` cannot be set now; null: it can.
    pub fn ampSetRefusal(self: *const Patch, which: AmpField) ?[]const u8 {
        if (self.amp_gate == null or self.amp.link == .off) return "no amplifier is read: nothing can be set";
        if (!self.amp.answering()) return "the amplifier is not answering: nothing can be set";
        if (self.amp.state.mode != .vc) return "set from here in voltage clamp only";
        const running = self.protocolRunning();
        return switch (which) {
            // Stepped with the pulse running, as at the rig; a family is at one holding.
            .holding => if (running) "the holding is not changed while a protocol runs" else null,
            // Its scale changes with it, which would end the family.
            .gain => if (running) "the gain is not changed while a protocol runs" else null,
            .filter => null,
            // A step that is playing would be another size at the cell at once.
            .command => if (running or self.on) "the command sensitivity is not changed while the DAC plays: switch the test pulse off first" else null,
        };
    }

    /// One step of a setting's pending value, from the pending one or else the present.
    /// Nothing is sent: `ampApply` sends. With Shift held the holding steps by 1 mV instead
    /// of 5, and the filter by five corners instead of one.
    pub fn ampStep(self: *Patch, which: AmpField, by: i32, shift: bool) void {
        if (self.ampSetRefusal(which)) |why| return self.ampSay(true, "{s}", .{why});
        const now = self.ampCurrent(which) orelse return self.ampSay(true, "the amplifier's value is not known: nothing can be set", .{});
        const from = if (self.amp_pending) |p| (if (ampFieldOf(p) == which) p else now) else now;
        const d: f64 = @floatFromInt(by);
        const next: mc.Setting = switch (from) {
            .holding_mv => |mv| .{ .holding_mv = std.math.clamp(@round(mv) + d * @as(f64, if (shift) 1 else 5), -mc.holding_limit_mv, mc.holding_limit_mv) },
            .primary_gain => |g| blk: {
                var i: i32 = 0;
                for (mc.gains, 0..) |x, k| if (x == g) {
                    i = @intCast(k);
                };
                break :blk .{ .primary_gain = mc.gains[@intCast(std.math.clamp(i + by, 0, @as(i32, mc.gains.len - 1)))] };
            },
            .primary_filter_hz => |hz| blk: {
                const i = (mc.filterIndex(hz) orelse 47) + by * @as(i32, if (shift) 5 else 1);
                // Bypass (no filter at all) is not stepped into: it can be typed at Commander.
                break :blk .{ .primary_filter_hz = mc.besselHz(std.math.clamp(i, 1, mc.filter_index_max)).? };
            },
            .command_index => |c| .{ .command_index = @intCast(std.math.clamp(@as(i32, c) + by, 0, 2)) },
        };
        self.amp_typing = false;
        self.ampPend(next);
    }

    /// The pending value: what Apply would send. One that is what the amplifier has is none.
    pub fn ampPend(self: *Patch, what: mc.Setting) void {
        const which = ampFieldOf(what);
        self.amp_message_len = 0;
        const now = self.ampCurrent(which);
        self.amp_pending = if (now != null and std.meta.eql(now.?, what)) null else what;
        // Not on the screen until the next frame draws it.
        self.amp_pending_drawn = null;
        if (self.amp_pending != null) self.amp_in_use = true;
    }

    pub fn ampDiscard(self: *Patch) void {
        self.amp_pending = null;
        self.amp_pending_drawn = null;
        self.amp_typing = false;
        self.amp_message_len = 0;
    }

    /// Apply, as pressed or by Enter: the pending value is sent only if the last frame
    /// drew its "was, will be" line in the window (`amp_pending_drawn`), so that what
    /// will change has been seen before it does. Otherwise nothing is sent, the value
    /// stays pending, and the section says so.
    pub fn ampApply(self: *Patch) void {
        const want = self.amp_pending orelse return;
        const seen = if (self.amp_pending_drawn) |d| std.meta.eql(d, want) else false;
        if (!seen) {
            log.warn("Apply: the pending change of the amplifier was not on the screen, so it was not sent", .{});
            self.ampSay(true, "not sent: the change was not on the screen. Look at it, then Apply", .{});
            return;
        }
        self.ampSend();
    }

    /// The pending value sent to the amplifier and read back, and the section says what
    /// came of it. This is the one place a setting of the amplifier is asked to be
    /// changed: Apply (`ampApply`), or a script's step (`ampScript`).
    fn ampSend(self: *Patch) void {
        const want = self.amp_pending orelse return;
        const which = ampFieldOf(want);
        if (self.ampSetRefusal(which)) |why| {
            self.amp_pending = null;
            return self.ampSay(true, "{s}", .{why});
        }
        switch (want) {
            .holding_mv => |mv| if (!(@abs(mv) <= mc.holding_limit_mv)) {
                self.amp_pending = null;
                return self.ampSay(true, "a holding beyond {d} mV either way is not set from here", .{mc.holding_limit_mv});
            },
            else => {},
        }
        const gate = self.amp_gate.?;
        const answer = gate.ask(.{ .set = want }, 1500);
        self.amp_pending = null;
        self.amp_pending_drawn = null;
        self.amp_typing = false;
        self.ampSay(!answer.ok, "{s}{s}", .{ if (answer.ok) "set: " else "", answer.text() });
        // As the amplifier reads now, at once.
        var seen: u32 = 0;
        _ = gate.read(&self.amp, &seen);
    }

    /// A script's step (`amp=holding:-10`): the value pended and applied, as the two
    /// presses would. Only with the imitated amplifier, unless the run was started for
    /// the rig's check (DIMNA_RIG_CHECK_MULTICLAMP_SET=1; main.zig).
    pub fn ampScript(self: *Patch, what: mc.Setting) void {
        if (self.amp_script_stopped) {
            log.warn("script: a set before did not go as asked, so this one is not sent", .{});
            return self.ampSay(true, "the script's sets stopped after one that did not go as asked: nothing was sent", .{});
        }
        if (!self.amp_script_ok) {
            log.warn("a script may set the amplifier only when it is the imitated one (DIMNA_TEST_MULTICLAMP=fake): nothing was sent", .{});
            return self.ampSay(true, "a script may not set a real amplifier: nothing was sent", .{});
        }
        self.ampPend(what);
        if (self.amp_pending != null) self.ampSend();
        log.info("script: amplifier: {s}", .{self.amp_message_buf[0..self.amp_message_len]});
        // A step refused, failed or read back otherwise: the script sets nothing more,
        // so that nothing is sent after something unexpected.
        if (self.amp_message_bad) {
            self.amp_script_stopped = true;
            log.warn("script: that set did not go as asked, so the script's later sets of the amplifier are refused", .{});
        }
    }

    /// The holding's value is typed: click on it.
    pub fn ampStartTyping(self: *Patch) void {
        if (self.ampSetRefusal(.holding)) |why| return self.ampSay(true, "{s}", .{why});
        self.amp_typing = true;
        self.amp_typed_len = 0;
        self.amp_pending = null;
        self.amp_pending_drawn = null;
        self.amp_in_use = true;
    }

    /// Enter and Esc while a value of the amplifier is pending or typed, and the digits
    /// of one being typed. Enter sends; Esc discards. Called before the display's keys.
    pub fn takeAmpKeys(self: *Patch, in: *Input) void {
        if (!self.amp_typing and self.amp_pending == null) return;
        var enter = false;
        var esc = false;
        var kept: usize = 0;
        for (in.keys[0..in.num_keys]) |k| {
            if (k.isNamed(.enter)) {
                enter = true;
            } else if (k.isNamed(.escape)) {
                esc = true;
            } else if (self.amp_typing and k.isNamed(.backspace)) {
                self.amp_typed_len -|= 1;
            } else if (!self.amp_typing) {
                in.keys[kept] = k;
                kept += 1;
            }
        }
        in.num_keys = kept;
        if (self.amp_typing) {
            for (in.text[0..in.text_len]) |ch| {
                const ok = (ch >= '0' and ch <= '9') or ch == '.' or (ch == '-' and self.amp_typed_len == 0);
                if (ok and self.amp_typed_len < self.amp_typed_buf.len) {
                    self.amp_typed_buf[self.amp_typed_len] = ch;
                    self.amp_typed_len += 1;
                }
            }
            in.text_len = 0;
        }
        if (esc) return self.ampDiscard();
        if (!enter) return;
        if (self.amp_typing) {
            self.amp_typing = false;
            if (self.amp_typed_len == 0) return;
            const mv = std.fmt.parseFloat(f64, self.amp_typed_buf[0..self.amp_typed_len]) catch return self.ampSay(true, "not a number", .{});
            if (!(@abs(mv) <= mc.holding_limit_mv)) return self.ampSay(true, "a holding beyond {d} mV either way is not set from here", .{mc.holding_limit_mv});
            self.ampPend(.{ .holding_mv = mv });
            // Typed and Enter: the value is pending, and one more Enter (or Apply) sends it.
            return;
        }
        self.ampApply();
    }

    /// Why a command in mV cannot be played now, with a `[multiclamp]` table in the
    /// config: the amplifier, asked this moment, does not report voltage clamp for the
    /// channel, or does not answer, or its command input is off
    /// (multiclamp_poll.zig's `outputRefusal`). Null: it can be played, or the config has
    /// no such table and dimna knows nothing of the amplifier.
    pub fn outputRefusal(self: *Patch, buf: []u8) ?[]const u8 {
        if (self.amp.link == .off) return null;
        if (self.amp_gate) |g| if (mc_poll.outputRefusal(g, buf)) |why| return why;
        if (self.amp_gate == null) {
            if (!self.amp.answering()) return mc_poll.not_answering_refusal;
            if (self.amp.state.mode != .vc) return std.fmt.bufPrint(buf, "the amplifier is in {s} ({s}), not voltage clamp", .{ self.amp.state.mode.words(), self.amp.state.mode.name() }) catch "the amplifier is not in voltage clamp";
        }
        if (!(self.o.command_mv_per_v > 0)) return "the amplifier's external command input is off: set it to 20 or 100 mV/V";
        return null;
    }

    /// The scales in force, as main.zig follows the amplifier (multiclamp_poll.zig's
    /// `Scales`), every turn. A change of the current's scale: the samples from here on
    /// are read with the new one, and the window being measured is let go (its pulses
    /// were taken at the old scale): no point on the strip from it, and the 25 pulses
    /// are counted afresh. A change of the command's: the pulse is stopped (a step that
    /// plays would be another size at the cell), a protocol too, and the amplitude is
    /// kept within what the limit at the DAC now allows at the cell.
    pub fn setScales(self: *Patch, s: mc_poll.Scales) void {
        self.scales_stale = s.stale;
        self.scales_from_amp = .{ s.pa_from_amp, s.command_from_amp };
        const vpc = self.o.adc_v_per_bit;
        if (!(vpc > 0)) return;
        const pa_now = self.o.pa_per_count / vpc;
        const pa_changed = s.pa_per_v > 0 and @abs(s.pa_per_v - pa_now) > 1e-9 * @abs(pa_now);
        const cmd_changed = s.command_mv_per_v != self.o.command_mv_per_v;
        if (!pa_changed and !cmd_changed) return;
        if (pa_changed) self.o.pa_per_count = vpc * s.pa_per_v;
        if (cmd_changed) {
            const was = self.o.command_mv_per_v;
            self.o.command_mv_per_v = s.command_mv_per_v;
            if (s.command_mv_per_v > 0) self.o.mv_per_count = vpc * s.command_mv_per_v;
            if (self.on) {
                self.on = false;
                self.killed = true;
                self.request = .{ .on = false, .kill = true };
                self.setPulseNote("the amplifier's command sensitivity changed ({d} to {d} mV/V): the pulse was stopped", .{ was, s.command_mv_per_v });
            }
            if (self.protocolRunning()) self.proto_ask = .stop;
            const most = self.maxAmplitude();
            if (most >= 1) self.amplitude_mv = std.math.clamp(self.amplitude_mv, -most, most);
            self.typing = null;
        }
        self.meter.settings.pa_per_count = self.o.pa_per_count;
        self.meter.settings.mv_per_count = self.o.mv_per_count;
        // What was being averaged was at the old scale: let go, and measured afresh a
        // little after now (`feed` begins the window again once past `clean_from`;
        // `windowDone` gives no point while settling).
        self.meter.reset();
        self.len = 0;
        self.buf_first = self.next;
        self.clean_from = self.next + @as(i64, @intFromFloat(0.05 * self.o.sample_rate));
        self.settling = true;
        self.scale_changes += 1;
        // The holding current too: its mean was of volts at the old gain.
        if (pa_changed) self.hold = null;
        if (pa_changed) self.restClear();
    }

    fn setPulseNote(self: *Patch, comptime fmt: []const u8, args: anytype) void {
        var w: std.Io.Writer = .fixed(&self.pulse_note_buf);
        w.print(fmt, args) catch {};
        self.pulse_note_len = w.buffered().len;
    }

    /// The amplifier as main.zig last read it from the poller, and what the config
    /// expects of it. Kept by value: shown until the next.
    pub fn setAmplifier(self: *Patch, snap: *const mc_poll.Snapshot, expect: *const mc_poll.Expect) void {
        self.amp = snap.*;
        self.amp_expect = expect.*;
        const fresh = snap.reads != self.amp_reads_seen or snap.sets != self.amp_sets_seen;
        const by_dimna = snap.sets != self.amp_sets_seen;
        self.amp_reads_seen = snap.reads;
        self.amp_sets_seen = snap.sets;
        // The holding while a family plays, and for a little after it (the amplifier is
        // read about once a second): one that moves, an amplifier that goes silent or
        // leaves voltage clamp, and the family's levels are no longer known as
        // potentials.
        if (self.family != null and self.proto.run == self.family_run and !self.family_hold_done and self.familyHoldWatched()) switch (self.family_hold) {
            .known => |was| if (self.holdingNow()) |now| {
                const ended = self.proto.state != .running;
                if (@abs(now - was) <= 0.05) {
                    if (fresh) self.family_hold_seen_at = self.next;
                } else if (ended and (by_dimna or self.family_hold_seen_at >= self.proto.ended)) {
                    // Made after the family ended: it played at the holding it had.
                    self.family_hold_done = true;
                } else {
                    const after_s = if (ended) @max(0, @as(f64, @floatFromInt(self.next - self.proto.ended)) / self.o.sample_rate) else 0;
                    self.family_hold = .{ .changed = .{ .from = was, .to = now, .after_s = after_s } };
                    if (after_s == 0) {
                        log.warn("the amplifier's holding changed while protocol \"{s}\" played: {d} mV to {d} mV. Its sweeps are shown as the command, from the holding", .{ self.family_p.name(), was, now });
                    } else log.warn("the amplifier's holding was {d} mV when protocol \"{s}\" ended and read {d} mV {d:.1} s later, the read before having been in the run: it may have changed in the run. Its sweeps are shown as the command, from the holding", .{ was, self.family_p.name(), now, after_s });
                }
            } else {
                self.family_hold = .lost;
            },
            .changed => |c| if (self.holdingNow()) |now| {
                self.family_hold = .{ .changed = .{ .from = c.from, .to = now, .after_s = c.after_s } };
            },
            .unknown, .lost => {},
        };
        self.checkHoldMeter();
    }

    /// The family shown is being played, or ended less than `family_hold_after_s` ago:
    /// a change of the holding seen now may have been made while it played.
    fn familyHoldWatched(self: *const Patch) bool {
        return switch (self.proto.state) {
            .running => true,
            .completed, .stopped => @as(f64, @floatFromInt(self.next - self.proto.ended)) < family_hold_after_s * self.o.sample_rate,
            .idle, .refused => false,
        };
    }

    /// What the sweeps' levels are, in mV at the cell, as the sweeps' screen and the
    /// plot of the family show them: the command alone, or the command and the holding
    /// it was played from (`FamilyHold.known`).
    /// " (family 7 of 9, gap 52 ms)": which of a segments family sweep `k` is, and the
    /// segment whose duration changes, if one does, as it was in that sweep.
    fn sweepWhich(self: *const Patch, buf: []u8, fam: *const protocol.Family, k: usize) []const u8 {
        const p = &self.family_p;
        const j = fam.sweeps[k].family;
        var w: std.Io.Writer = .fixed(buf);
        w.print(" (family {d} of {d}", .{ j + 1, p.count }) catch {};
        for (p.segs(), 0..) |*sg, i| {
            if (sg.duration.constant(p, p.count)) continue;
            var lb: [48]u8 = undefined;
            w.print(", {s} {d} ms", .{ if (sg.name().len > 0) sg.name() else protocol.segmentLabel(&lb, p, i), protocol.roundTo(p.segmentMs(i, j), 1) }) catch {};
            break;
        }
        w.writeAll(")") catch {};
        return w.buffered();
    }

    pub fn familyHoldingMv(self: *const Patch) ?f64 {
        return switch (self.family_hold) {
            .known => |h| h,
            .unknown, .changed, .lost => null,
        };
    }

    /// The amplifier's holding potential in mV, to a tenth: while it answers, is in
    /// voltage clamp, and the scale of its holding was read. It is the amplifier's
    /// holding DAC, which in voltage clamp is the holding and the pipette offset
    /// together (multiclamp.zig). Null: not known.
    pub fn holdingNow(self: *const Patch) ?f64 {
        if (!self.amp.answering() or self.amp.state.mode != .vc) return null;
        const h = self.amp.state.holding() orelse return null;
        const r = @round(h * 10) / 10;
        return if (r == 0) 0 else r;
    }

    /// The top row's instruments, " · " between them: as many, from the first, as are
    /// no wider than `room` in `face` (the first always). The amplifier is among them
    /// while it answers, and only then.
    fn instrumentText(self: *const Patch, buf: []u8, face: *const font.Font, room: f32) []const u8 {
        var w: std.Io.Writer = .fixed(buf);
        w.writeAll(self.nameOf(2)) catch {};
        if (self.amp.answering()) {
            var name: [48]u8 = undefined;
            const before = w.buffered().len;
            w.print("{s}{s}", .{ instrument_separator, self.amp.instrument(&name) }) catch {};
            if (face.width(w.buffered()) > room) w.end = before;
        }
        for (self.instrument_buf[0..self.num_instruments], self.instrument_len[0..self.num_instruments]) |*name, len| {
            const before = w.buffered().len;
            w.print("{s}{s}", .{ instrument_separator, name[0..len] }) catch {};
            if (face.width(w.buffered()) > room) {
                w.end = before;
                break;
            }
        }
        return w.buffered();
    }

    /// The current channel's name (0), the command's (1), the top bar's title (2).
    fn nameOf(self: *const Patch, which: usize) []const u8 {
        return self.name_buf[which][0..self.name_len[which]];
    }

    pub fn deinit(self: *Patch) void {
        self.meter.deinit(self.gpa);
        self.freeBuffers();
        self.dropFamily();
        self.gpa.destroy(self.library);
    }

    // ---- Protocols ----

    /// The protocols folder; "" when none can be found (no home folder).
    pub fn protocolDir(self: *const Patch) []const u8 {
        return self.dir_buf[0..self.dir_len];
    }

    /// Reads the protocols folder anew (the Protocol section's stepper and its reload).
    /// The file that was chosen stays chosen if it is still there. Only reads.
    pub fn rescan(self: *Patch) void {
        const io = self.io orelse return;
        var was_buf: [96]u8 = undefined;
        var was: []const u8 = "";
        if (self.chosen < self.library.n) {
            const f = self.library.entries[self.chosen].file();
            @memcpy(was_buf[0..f.len], f);
            was = was_buf[0..f.len];
        }
        self.library.scan(self.gpa, io, self.protocolDir());
        self.chosen = for (self.library.slice(), 0..) |*e, i| {
            if (std.mem.eql(u8, e.file(), was)) break i;
        } else @min(self.chosen, self.library.n -| 1);
        self.pruneEdits();
    }

    /// Whether a part of the column that gives way by itself is shown in this frame.
    fn autoShown(self: *const Patch, part: ColumnPart) bool {
        const steps = self.view == .steps;
        const at: u8 = switch (part) {
            .amp => 1,
            .hints => 2,
            .prepost => 3,
            // The line that only says there is no amplifier.
            .amp_line => 4,
            .plot => 5,
            .cell => if (steps) 6 else 7,
            .values => if (steps) 7 else 6,
            // Then the amplifier's settings opened by hand keep only those that can be
            // set here (and a change pending).
            .amp_details => 8,
            // Last, the amplifier's warnings and a refusal are said in a short line
            // instead of in full; and at the very last the settings fold again.
            .long_warnings => 9,
            .amp_open => 10,
        };
        return self.auto_level < at;
    }

    fn foldShown(self: *const Patch, fold: Fold, part: ColumnPart) bool {
        return switch (fold) {
            .auto => self.autoShown(part),
            .open => true,
            .closed => false,
        };
    }

    // ---- A protocol's values, changed in the window ----
    //
    // The file supplies the values a protocol starts with; the window holds the ones
    // that will be played. Changing one never writes anything: not to the file (dimna
    // only reads the folder) and not to the 1401 (a value is sent when Run is pressed,
    // after every check Run makes).

    fn editIndex(self: *const Patch, file: []const u8) ?usize {
        for (self.edits[0..self.n_edits], 0..) |*e, i| {
            if (std.mem.eql(u8, e.file(), file)) return i;
        }
        return null;
    }

    fn dropEdit(self: *Patch, i: usize) void {
        self.n_edits -= 1;
        self.edits[i] = self.edits[self.n_edits];
    }

    /// After the folder was read again: the changed values of a file that is no longer
    /// there are forgotten, and so are those that are now what the file says. Values
    /// that differ from the file are kept, whatever the file has become.
    fn pruneEdits(self: *Patch) void {
        var i: usize = 0;
        while (i < self.n_edits) {
            const e = &self.edits[i];
            const entry = for (self.library.slice()) |*le| {
                if (std.mem.eql(u8, le.file(), e.file())) break le;
            } else null;
            if (entry == null or (entry.?.usable and protocol.sameValues(&entry.?.request.p, &e.working))) self.dropEdit(i) else i += 1;
        }
    }

    /// The chosen protocol as it will be played: the file's values, or those changed
    /// here. Null: none is chosen, or its file is not a protocol.
    pub fn workingProtocol(self: *const Patch) ?protocol.Protocol {
        const entry = self.chosenEntry() orelse return null;
        if (!entry.usable) return null;
        // A segments protocol is played as its file has it: its values are not
        // changed here (the designer will).
        if (entry.request.p.kind == .segments) return entry.request.p;
        const i = self.editIndex(entry.file()) orelse return entry.request.p;
        var p = self.edits[i].working;
        p.setName(entry.request.p.name());
        return p;
    }

    /// The values to be played are not the file's.
    pub fn protocolEdited(self: *const Patch) bool {
        const entry = self.chosenEntry() orelse return false;
        const w = self.workingProtocol() orelse return false;
        return !protocol.sameValues(&w, &entry.request.p);
    }

    /// The file is not what it was when its values were first changed here: they are
    /// kept all the same, and `revertProtocol` takes the file as it is now.
    pub fn fileChangedUnderEdits(self: *const Patch) bool {
        const entry = self.chosenEntry() orelse return false;
        const i = self.editIndex(entry.file()) orelse return false;
        return entry.usable and !protocol.sameValues(&entry.request.p, &self.edits[i].base);
    }

    /// One value of the chosen protocol a step up or down (`protocol.stepped`), `coarse`
    /// with Shift. Not while a run plays. Nothing is asked of the 1401.
    pub fn stepField(self: *Patch, field: protocol.Field, by: i32, coarse: bool) void {
        if (by == 0 or self.protocolRunning()) return;
        const now = self.workingProtocol() orelse return;
        if (now.kind != .steps) return;
        self.typing = null;
        self.setWorking(protocol.stepped(now, field, by, coarse, protocol.longestStepMs(self.rig())));
    }

    /// One value as it was typed. One that no protocol file may hold is not taken, and
    /// the Protocol section says what it may be.
    pub fn setField(self: *Patch, field: protocol.Field, v: f64) void {
        if (self.protocolRunning()) return;
        const now = self.workingProtocol() orelse return;
        var msg: protocol.Message = .{};
        if (protocol.withValue(now, field, v, &msg)) |to| self.setWorking(to) else self.proto_message = msg;
    }

    fn setWorking(self: *Patch, to: protocol.Protocol) void {
        const entry = self.chosenEntry() orelse return;
        if (entry.request.p.kind != .steps) return;
        const now = self.workingProtocol() orelse return;
        self.proto_message = .{};
        if (protocol.sameValues(&to, &now)) return;
        const i = self.editIndex(entry.file()) orelse new: {
            if (self.n_edits == self.edits.len) return;
            const e = &self.edits[self.n_edits];
            e.* = .{ .base = entry.request.p };
            e.file_len = @min(entry.file().len, e.file_buf.len);
            @memcpy(e.file_buf[0..e.file_len], entry.file()[0..e.file_len]);
            self.n_edits += 1;
            break :new self.n_edits - 1;
        };
        self.edits[i].working = to;
        // Back at what the file says: no longer changed.
        if (protocol.sameValues(&to, &entry.request.p)) self.dropEdit(i);
    }

    /// A value is typed from now: digits, a minus and a point; Enter takes it, Esc
    /// leaves it as it was.
    pub fn startTyping(self: *Patch, field: protocol.Field) void {
        const w = self.workingProtocol() orelse return;
        if (self.protocolRunning() or w.kind != .steps) return;
        self.typing = field;
        self.typed_len = 0;
    }

    /// While a value is typed every key is its text: none of them reaches the notes,
    /// the key summary or the display's own keys (F12 was taken before this).
    pub fn takeEntryKeys(self: *Patch, in: *Input) void {
        const field = self.typing orelse return;
        var done: enum { no, take, leave } = .no;
        for (in.keys[0..in.num_keys]) |k| switch (k) {
            .named => |n| switch (n) {
                .enter => done = .take,
                .escape => done = .leave,
                .backspace => self.typed_len -|= 1,
                else => {},
            },
            else => {},
        };
        for (in.text[0..in.text_len]) |ch| {
            const ok = (ch >= '0' and ch <= '9') or ch == '.' or (ch == '-' and self.typed_len == 0);
            if (ok and self.typed_len < self.typed_buf.len) {
                self.typed_buf[self.typed_len] = ch;
                self.typed_len += 1;
            }
        }
        in.num_keys = 0;
        in.text_len = 0;
        switch (done) {
            .no => {},
            .leave => self.typing = null,
            .take => {
                self.typing = null;
                // Nothing typed: the value stays.
                if (self.typed_len > 0) self.setField(field, std.fmt.parseFloat(f64, self.typed_buf[0..self.typed_len]) catch std.math.nan(f64));
            },
        }
    }

    /// The file's values again (the file as it is now).
    pub fn revertProtocol(self: *Patch) void {
        if (self.protocolRunning()) return;
        const entry = self.chosenEntry() orelse return;
        if (self.editIndex(entry.file())) |i| self.dropEdit(i);
        self.proto_message = .{};
        self.typing = null;
    }

    /// Why Run would refuse the chosen protocol as it stands (the checks Run makes, as
    /// the 1401's source makes them again): in `msg`. False: nothing is wrong with it.
    pub fn protocolRefusal(self: *const Patch, msg: *protocol.Message) bool {
        const entry = self.chosenEntry() orelse return false;
        if (!entry.usable) {
            msg.* = entry.message;
            return true;
        }
        const w = self.workingProtocol().?;
        const r = self.rig();
        // A segments protocol is checked at the amplifier's holding, as it would be
        // played now; not known, it is refused (and `check` says so).
        if (w.kind == .segments) return protocol.checkAt(&w, r, self.holdingNow(), msg) == null;
        if (protocol.check(&w, r, msg) != null) return false;
        // The common ones in fewer words, in the order `check` makes them; any other
        // as it says it.
        const limit = r.dac_limit_mv * r.command_mv_per_v / 1000;
        const longest = protocol.longestStepMs(r);
        const sweep_ms = w.pre_ms + w.step_ms + w.post_ms;
        const least_interval = @max(sweep_ms, w.step_ms + protocol.window_ms);
        for (0..w.count) |k| {
            const level = w.levelMv(k);
            if (@abs(level) > limit + 1e-9) {
                msg.set("refused: sweep {d} is {s}{d} mV at the cell. The limit allows -{d} to +{d} mV (dac_limit_mv = {d})", .{ k + 1, plus(level), level, limit, limit, r.dac_limit_mv });
                return true;
            }
        }
        if (w.step_ms > longest) {
            msg.set("refused: a step of {d} ms is too long. At most {d} ms here (wave_s of [ced1401] makes it longer)", .{ w.step_ms, longest });
        } else if (w.interval_ms < least_interval) {
            msg.set("refused: every {d} ms is too short for these times. {d} ms or more", .{ w.interval_ms, least_interval });
        }
        return true;
    }

    /// With a protocol of voltage steps chosen while the amplifier reports current
    /// clamp or I=0: the line that says so. Null otherwise, and when the amplifier is
    /// not answering (its mode is then not known).
    pub fn ampModeWarning(self: *const Patch, buf: []u8) ?[]const u8 {
        const entry = self.chosenEntry() orelse return null;
        if (!entry.usable or !self.amp.answering() or self.amp.state.mode == .vc) return null;
        const w = self.workingProtocol() orelse return null;
        return std.fmt.bufPrint(buf, "the amplifier is in {s} ({s}): this protocol's {s} in mV, for voltage clamp. Run will be refused.", .{ self.amp.state.mode.words(), self.amp.state.mode.name(), if (w.kind == .steps) "steps are" else "levels are" }) catch null;
    }

    /// Run would be carried out now.
    pub fn canRun(self: *const Patch) bool {
        var msg: protocol.Message = .{};
        return self.chosenEntry() != null and !self.protocolRunning() and !self.protocolRefusal(&msg);
    }

    /// The next protocol file down or up the list, which is read anew first.
    pub fn chooseProtocol(self: *Patch, by: i32) void {
        self.rescan();
        self.proto_message = .{};
        const n: i32 = @intCast(self.library.n);
        if (n == 0) return;
        self.chosen = @intCast(@mod(@as(i32, @intCast(self.chosen)) + by, n));
    }

    fn chosenEntry(self: *const Patch) ?*const protocol.Entry {
        return if (self.chosen < self.library.n) &self.library.entries[self.chosen] else null;
    }

    /// What a protocol is played on here, as the 1401's source will see it.
    fn rig(self: *const Patch) protocol.Rig {
        return .{
            .sample_rate = self.o.sample_rate,
            .region_samples = self.o.region_samples,
            .dac_limit_mv = self.o.dac_limit_mv,
            .command_mv_per_v = self.o.command_mv_per_v,
        };
    }

    pub fn protocolRunning(self: *const Patch) bool {
        return self.proto_waiting or self.proto.state == .running;
    }

    /// Run: the chosen protocol is asked of the 1401, unless its file has a mistake or
    /// this rig cannot play it (a level beyond the limit): then nothing is asked, and
    /// the Protocol section says why. The test pulse is off from here on, until it is
    /// switched on again by hand.
    pub fn runProtocol(self: *Patch) void {
        if (self.protocolRunning()) return;
        const e = self.chosenEntry() orelse return;
        var msg: protocol.Message = .{};
        if (self.protocolRefusal(&msg)) {
            // (A file that is not a protocol says so in its own line already.)
            if (e.usable) self.proto_message = msg;
            if (e.usable) log.warn("protocol \"{s}\" ({s}): {s}. Nothing was asked of the 1401", .{ e.request.p.name(), e.request.path(), msg.get() });
            return;
        }
        // With a [multiclamp] table: only while the amplifier, asked now, says voltage clamp.
        var why_buf: [300]u8 = undefined;
        if (self.outputRefusal(&why_buf)) |why| {
            self.proto_message.set("Run refused: {s}", .{why});
            log.warn("protocol \"{s}\" ({s}): refused: {s}. Nothing was asked of the 1401", .{ e.request.p.name(), e.request.path(), why });
            return;
        }
        self.typing = null;
        var req = e.request;
        req.p = self.workingProtocol().?;
        req.edited = self.protocolEdited();
        req.file_p = e.request.p;
        if (req.p.kind == .segments) {
            // Played from the amplifier's holding as it is now (refused above when not
            // known). Not the file's: said, the file's offered at Apply, and played
            // from this one only at a second Run with nothing changed between.
            const h = self.holdingNow().?;
            if (!protocol.holdingIsFiles(&req.p, h)) {
                const same = if (self.hold_mismatch) |m| m.chosen == self.chosen and m.holding_mv == h else false;
                if (!same) {
                    self.hold_mismatch = .{ .chosen = self.chosen, .holding_mv = h };
                    const can_set = self.ampSetRefusal(.holding) == null and @abs(req.p.holding_mv) <= mc.holding_limit_mv;
                    if (can_set) self.ampPend(.{ .holding_mv = req.p.holding_mv });
                    self.proto_message.set("\"{s}\" is written for a holding of {d} mV, and the amplifier holds {d} mV. Its levels are potentials at the cell and would be played as written, but at the holding (between sweeps, and its segments at \"hold\") the cell would be at {d} mV, not {d} mV. {s}, or Run again to play it from {d} mV", .{
                        req.p.name(), req.p.holding_mv, h, h, req.p.holding_mv, if (can_set) "Apply in the Amplifier section sets the holding to the file's" else "Set the holding at the amplifier", h,
                    });
                    log.warn("protocol \"{s}\" ({s}): written for a holding of {d} mV; the amplifier holds {d} mV. Not played: Run again to play it from {d} mV", .{ req.p.name(), e.request.path(), req.p.holding_mv, h, h });
                    return;
                }
                log.warn("protocol \"{s}\": played from the amplifier's holding of {d} mV, not the file's {d} mV (Run pressed again), the levels as written", .{ req.p.name(), h, req.p.holding_mv });
            }
            req.holding_mv = h;
            req.chooseSeed(@as(u64, @bitCast(self.clock_ms)) *% 0x9e37_79b9_7f4a_7c15 +% self.chosen);
        }
        self.hold_mismatch = null;
        // The protocol's section has the room again (`ampKept`).
        self.amp_in_use = false;
        self.family_from_mv = req.holding_mv orelse 0;
        self.family_seed = req.seed;
        self.proto_message = .{};
        self.pulse_was_on = self.on;
        self.on = false;
        self.killed = false;
        self.request = null;
        self.proto_ask = .{ .run = req };
        self.family_p = req.p;
        self.proto_waiting = true;
        self.not_recording = self.rec.state != .recording;
    }

    /// The Protocol section's Stop: the run ends, and the 1401 goes on playing 0 V.
    pub fn stopProtocol(self: *Patch) void {
        if (self.protocolRunning()) self.proto_ask = .stop;
    }

    pub fn takeProtocol(self: *Patch) ?dimna.types.ProtocolCommand {
        defer self.proto_ask = null;
        return self.proto_ask;
    }

    /// The run was asked for and could not even be handed to the acquisition thread.
    pub fn protocolNotAsked(self: *Patch) void {
        self.proto_waiting = false;
        self.proto_message.set("the run could not be asked for: nothing is played", .{});
    }

    /// What the 1401's source says of its last run. Called every turn.
    pub fn protocolStatus(self: *Patch, st: *const protocol.Status) void {
        if (st.run == self.proto.run and st.state == self.proto.state and st.begun == self.proto.begun) return;
        const new_run = st.run != self.proto.run;
        self.proto = st.*;
        if (new_run) self.proto_waiting = false;
        switch (st.state) {
            .idle => {},
            .refused => if (new_run) {
                self.proto_message = st.message;
            },
            .running, .completed, .stopped => {
                if (self.family_run != st.run) {
                    // The same times as the last family's: the part of them shown stays
                    // (the onset again, say). Other times: the whole sweep.
                    const same = if (self.family) |*f| std.meta.eql(f.t, st.timing) else false;
                    if (!same) self.time.whole();
                    if (!same) self.steps_y = null;
                    // Other times: the views kept are of spans the new sweep may not
                    // have. They are forgotten, and this view is the first again.
                    if (!same) self.views.clear();
                    self.box = null;
                    self.time.drag_from = null;
                    self.grab = null;
                    self.dropFamily();
                    self.family_run = st.run;
                    // The holding this family is played from: as the amplifier has it now.
                    self.family_hold = if (self.holdingNow()) |h| .{ .known = h } else .unknown;
                    self.family_hold_seen_at = self.next;
                    self.family_hold_done = false;
                    self.highlight = null;
                    self.view = .steps;
                    self.makeFamily(st) catch |e| self.proto_message.set("the sweeps cannot be shown ({t}); the run goes on", .{e});
                }
                if (st.state == .stopped) {
                    if (self.family) |*f| f.stopAt(st.ended);
                }
            },
        }
    }

    fn makeFamily(self: *Patch, st: *const protocol.Status) !void {
        const scratch = try self.gpa.alloc(f32, st.timing.sweep());
        errdefer self.gpa.free(scratch);
        var plan = try protocol.Plan.init(self.gpa, &self.family_p, self.o.sample_rate, self.family_from_mv, self.family_seed);
        defer plan.deinit();
        self.family = try protocol.Family.init(self.gpa, &plan, st.timing, st.start, .{
            .channels = self.o.channels,
            .current_index = self.o.current_index,
            .command_index = self.o.command_index,
            .pa_per_count = self.o.pa_per_count,
            .mv_per_count = self.o.mv_per_count,
        });
        self.scratch = scratch;
        self.hold_sweeps_seen = 0;
    }

    fn dropFamily(self: *Patch) void {
        if (self.family) |*f| f.deinit();
        self.family = null;
        self.gpa.free(self.scratch);
        self.scratch = &.{};
    }

    /// The sweep drawn bright: the one chosen, else the newest begun. Null before any.
    pub fn shownSweep(self: *const Patch) ?usize {
        const f = &(self.family orelse return null);
        if (f.begun == 0) return null;
        return @min(self.highlight orelse f.begun - 1, f.begun - 1);
    }

    /// The sweep before or after is the bright one (, and . with the sweeps shown). Of
    /// the display only. At either end nothing changes.
    pub fn stepHighlight(self: *Patch, by: i32) void {
        const now = self.shownSweep() orelse return;
        const last: i32 = @intCast(self.family.?.begun - 1);
        self.highlight = @intCast(std.math.clamp(@as(i32, @intCast(now)) + by, 0, last));
    }

    pub const TimePart = enum { whole, onset, offset };
    /// Around the step's start and its end: from so long before to so long after.
    pub const jump_before_ms = 2.0;
    pub const jump_after_ms = 20.0;

    /// What `part` of the sweeps' time is, in samples from a sweep's first; null: there
    /// is no family.
    pub fn timePart(self: *const Patch, part: TimePart) ?[2]f64 {
        const f = &(self.family orelse return null);
        const len: f64 = @floatFromInt(f.t.sweep());
        const edge: f64 = @floatFromInt(switch (part) {
            .whole => return .{ 0, len },
            .onset => f.t.pre,
            .offset => f.t.pre + f.t.step,
        });
        const per_ms = self.o.sample_rate / 1000;
        return .{ @max(0, edge - jump_before_ms * per_ms), @min(len, edge + jump_after_ms * per_ms) };
    }

    /// Shows the whole sweep, or the step's onset or its end (the tails): the buttons of
    /// the Protocol section, and w, o, t. Of the display only.
    pub fn showTime(self: *Patch, part: TimePart) void {
        const span = self.timeTarget(part) orelse return;
        self.viewBefore();
        if (part == .whole) self.time.whole() else self.time.set(span[0], span[1], self.family.?.t.sweep());
        self.view_discrete = true;
    }

    /// Where o and t (and their buttons) go. With the whole sweep shown: `timePart`.
    /// Closer than that already: as much time as is shown now, moved so that the step's
    /// start (or its end) is as far from the left as `timePart` has it (2 of 22 ms).
    /// The time base that was set stays.
    pub fn timeTarget(self: *const Patch, part: TimePart) ?[2]f64 {
        const usual = self.timePart(part) orelse return null;
        if (part == .whole or !self.time.zoomed()) return usual;
        const f = &self.family.?;
        const len: f64 = @floatFromInt(f.t.sweep());
        const now = self.time.shown(f.t.sweep());
        const width = now[1] - now[0];
        const edge: f64 = @floatFromInt(if (part == .onset) f.t.pre else f.t.pre + f.t.step);
        const from = std.math.clamp(edge - width * jump_before_ms / (jump_before_ms + jump_after_ms), 0, @max(0, len - width));
        return .{ from, from + width };
    }

    /// Which of the three is shown now, if any.
    pub fn timeShown(self: *const Patch) ?TimePart {
        const f = &(self.family orelse return null);
        if (!self.time.zoomed()) return .whole;
        const now = self.time.shown(f.t.sweep());
        for ([_]TimePart{ .onset, .offset }) |part| {
            const span = self.timeTarget(part).?;
            if (@abs(span[0] - now[0]) < 0.5 and @abs(span[1] - now[1]) < 0.5) return part;
        }
        return null;
    }

    /// `half`: half the panel in pA when it is not a 1-2-5 value (set by a box); then
    /// `step` is the 1-2-5 step nearest above it.
    pub const StepsY = struct {
        centre: f64,
        step: i32,
        half: ?f64 = null,

        pub fn halfPa(self: StepsY) f64 {
            return self.half orelse stepValue(self.step);
        }
    };
    /// What of the sweeps is shown: the time (null: the whole sweep) and the current's
    /// scale (null: all of every sweep fits).
    pub const SweepView = struct { span: ?[2]f64 = null, y: ?StepsY = null };

    fn sweepView(self: *const Patch) SweepView {
        return .{ .span = self.time.span, .y = self.steps_y };
    }

    /// Before a change of the view that is made at once: a run of changes that still
    /// waits (wheel clicks, arrows) is an entry of its own first.
    fn viewBefore(self: *Patch) void {
        self.views.flush(self.sweepView());
    }

    /// Kept up with the view, once a frame: a change made at once is an entry, a run of
    /// changes one entry when it has rested (`view_history`), and a grab that is held
    /// does not rest.
    fn trackView(self: *Patch) void {
        const now = self.sweepView();
        if (self.views.len == 0 or self.view_discrete) {
            self.views.push(now);
        } else if (!std.meta.eql(now, self.view_seen)) {
            self.views.moved(self.clock_ms);
        }
        if (self.views.pending and (self.grab != null or self.left_down or self.right_down)) self.views.moved(self.clock_ms);
        _ = self.views.tick(now, self.clock_ms);
        self.view_seen = now;
        self.view_discrete = false;
    }

    /// u and Shift+u: the view before, or the one after. At either end nothing.
    pub fn stepView(self: *Patch, back: bool) void {
        if (self.family == null) return;
        const now = self.sweepView();
        const to = (if (back) self.views.undo(now) else self.views.redo(now)) orelse return;
        self.time.span = to.span;
        self.steps_y = to.y;
        self.view_seen = to;
    }
    /// The closest and the widest the sweeps' current scale goes: half the panel 1 pA
    /// (0.25 pA a division) to 1 uA.
    pub const y_step_least = 0;
    pub const y_step_most = 18;

    /// The sweeps' current scale as it is drawn: the owner's, or the one that fits every
    /// sample of every sweep so far.
    pub fn stepsScale(self: *const Patch) StepsY {
        if (self.steps_y) |y| return y;
        const fam = &(self.family orelse return .{ .centre = 0, .step = 5 });
        const lo = @as(f64, @floatFromInt(fam.cur_min)) * fam.pa_per_count;
        const hi = @as(f64, @floatFromInt(fam.cur_max)) * fam.pa_per_count;
        const need = @max((hi - lo) / 2 * 1.1, 1);
        var step: i32 = 0;
        while (step < y_step_most and stepValue(step) < need) step += 1;
        return .{ .centre = (lo + hi) / 2, .step = step };
    }

    /// The current's scale a 1-2-5 step closer (`by` -1) or wider, the value at the
    /// fraction `frac` of the plot's height (0 its top) staying where it is.
    pub fn zoomY(self: *Patch, by: i32, frac: f64) void {
        const now = self.stepsScale();
        var step = std.math.clamp(now.step + by, y_step_least, y_step_most);
        if (now.half) |half| {
            // From a scale a box set: to the 1-2-5 step next below or above it.
            step = y_step_least;
            while (step < y_step_most and stepValue(step) < half * (1 - 1e-9)) step += 1;
            if (by < 0) step = @max(y_step_least, step - 1) else if (stepValue(step) <= half * (1 + 1e-9)) step = @min(y_step_most, step + 1);
        }
        const at = now.centre + (1 - 2 * frac) * now.halfPa();
        self.steps_y = .{ .centre = at - (1 - 2 * frac) * stepValue(step), .step = step };
    }

    /// The current's scale moved by `divisions` of the plot (an eighth of its height
    /// each; positive: what is drawn moves down, larger values come into view).
    pub fn panY(self: *Patch, divisions: f64) void {
        const now = self.stepsScale();
        self.steps_y = .{ .centre = now.centre + divisions * now.halfPa() / 4, .step = now.step, .half = now.half };
    }

    /// The current's scale fitted, once, to what is shown of the bright sweep: the
    /// samples of it in the time shown, with a little room, on a 1-2-5 step. Nothing
    /// fits itself afterwards.
    /// The current's scale fits all of every sweep again, by itself.
    pub fn allY(self: *Patch) void {
        self.viewBefore();
        self.steps_y = null;
        self.view_discrete = true;
    }

    pub fn fitY(self: *Patch) void {
        const fam = &(self.family orelse return);
        const sw = self.shownSweep() orelse return;
        self.viewBefore();
        self.view_discrete = true;
        const counts = fam.current(sw);
        const span = self.time.shown(fam.t.sweep());
        const first: usize = @intFromFloat(@max(0, @floor(span[0])));
        if (counts.len == 0 or first >= counts.len) return;
        const last: usize = @min(counts.len - 1, @as(usize, @intFromFloat(@ceil(span[1]))));
        var lo = counts[first];
        var hi = counts[first];
        for (counts[first .. last + 1]) |v| {
            lo = @min(lo, v);
            hi = @max(hi, v);
        }
        const lo_pa = @as(f64, @floatFromInt(lo)) * fam.pa_per_count;
        const hi_pa = @as(f64, @floatFromInt(hi)) * fam.pa_per_count;
        // The middle on a whole division, so that the labels are round numbers; a step
        // wider if that leaves no room.
        const need = @max((hi_pa - lo_pa) / 2 * 1.15, 1);
        var step: i32 = y_step_least;
        while (step < y_step_most and stepValue(step) < need) step += 1;
        while (true) {
            const div = stepValue(step) / 4;
            const centre = @round((lo_pa + hi_pa) / 2 / div) * div;
            if (step == y_step_most or (centre + stepValue(step) >= hi_pa and centre - stepValue(step) <= lo_pa)) {
                self.steps_y = .{ .centre = centre, .step = step };
                return;
            }
            step += 1;
        }
    }

    /// The wheel and a grab on the sweeps' current: the plain wheel over it is its
    /// scale, a 1-2-5 step a click, about the pointer's height; the middle button held
    /// (or Shift and the left) over either panel takes hold of what is drawn, in time
    /// and (over the current) in pA, as the middle button moves the rows elsewhere.
    fn stepsYInput(self: *Patch, cur: Box, cmd: Box) void {
        const fam = &(self.family orelse {
            self.grab = null;
            return;
        });
        const plot = self.steps_plot;
        const height = plot.bottom - plot.top;
        if (self.wheel != 0 and inBox(cur, self.mouse) and height > 0) {
            const frac = std.math.clamp((self.mouse[1] - plot.top) / height, 0, 1);
            self.zoomY(if (self.wheel < 0) -1 else 1, frac);
        }
        const over_cur = inBox(cur, self.mouse);
        const over = over_cur or inBox(cmd, self.mouse);
        const held = self.middle_down or self.left_down;
        if (over and ((self.middle_click and self.middle_down) or (self.click and self.left_down and self.shift_click))) {
            self.grab = self.mouse;
            // Not a mark of time as well.
            self.time.drag_from = null;
            self.click = false;
        } else if (self.grab) |from| {
            if (!held) {
                self.grab = null;
                return;
            }
            const dx = self.mouse[0] - from[0];
            const dy = self.mouse[1] - from[1];
            if (cur[2] > 0 and dx != 0) self.time.pan(-@as(f64, dx) / cur[2], fam.t.sweep());
            // What is under the pointer goes with it: down the panel is towards less.
            if (height > 0 and dy != 0 and from[1] >= cur[1] and from[1] < cur[1] + cur[3]) self.panY(@as(f64, dy) / height * 8);
            self.grab = self.mouse;
        }
    }

    /// The pointer and the wheel on the sweeps' two panels: a drag marks the time to
    /// show, Alt+wheel (and a pinch) is closer or further about the pointer, sideways
    /// along. One wheel click is half as much time again, or a tenth of what is shown.
    fn stepsTimeInput(self: *Patch, cur: Box, cmd: Box) void {
        const fam = &(self.family orelse {
            self.time.drag_from = null;
            return;
        });
        const len = fam.t.sweep();
        const over = inBox(cur, self.mouse) or inBox(cmd, self.mouse);
        if (self.click and self.left_down and over) self.time.press(self.mouse[0]);
        if (!self.left_down and self.time.drag_from != null) {
            self.viewBefore();
            if (self.time.release(self.mouse[0], cur[0], cur[2], len)) self.view_discrete = true;
        }
        if (!over or cur[2] <= 0) return;
        const frac: f64 = (self.mouse[0] - cur[0]) / cur[2];
        if (self.time_wheel != 0) self.time.zoomAbout(frac, @exp(@as(f64, self.time_wheel) * (@log(1.5) / 15.0)), len);
        // Fingers apart: closer.
        if (self.pinch != 1) self.time.zoomAbout(frac, 1 / @as(f64, self.pinch), len);
        if (self.pan_wheel != 0) self.time.pan(@as(f64, self.pan_wheel) / 150.0, len);
    }

    /// The right button on the sweeps: held and moved it draws a box, and let go the
    /// box is what is shown, its time across both panels and (drawn on the current) its
    /// pA exactly, top to bottom. Drawn on the command it sets the time only. A box
    /// under `TimeZoom.drag_least_px` either way is not a zoom.
    fn stepsBoxInput(self: *Patch, cur: Box, cmd: Box) void {
        const fam = &(self.family orelse {
            self.box = null;
            return;
        });
        if (self.right_click and self.right_down and (inBox(cur, self.mouse) or inBox(cmd, self.mouse))) {
            self.box = .{ .from = self.mouse, .on_current = inBox(cur, self.mouse) };
            return;
        }
        const b = self.box orelse return;
        if (self.right_down) return;
        self.box = null;
        const m = self.boxMarked(b.from, b.on_current, cur) orelse return;
        const len = fam.t.sweep();
        self.viewBefore();
        const t0 = self.time.sampleAt((m[0] - cur[0]) / cur[2], len);
        const t1 = self.time.sampleAt((m[2] - cur[0]) / cur[2], len);
        if (b.on_current) {
            const plot = self.steps_plot;
            const now = self.stepsScale();
            const height = plot.bottom - plot.top;
            const hi = now.centre + (1 - 2 * @as(f64, (m[1] - plot.top) / height)) * now.halfPa();
            const lo = now.centre + (1 - 2 * @as(f64, (m[3] - plot.top) / height)) * now.halfPa();
            const half = std.math.clamp((hi - lo) / 2, y_half_least, stepValue(y_step_most));
            var step: i32 = y_step_least;
            while (step < y_step_most and stepValue(step) < half) step += 1;
            self.steps_y = .{ .centre = (hi + lo) / 2, .step = step, .half = if (stepValue(step) == half) null else half };
        }
        self.time.set(t0, t1, len);
        self.view_discrete = true;
    }

    /// The closest a box sets the current's scale: half the panel 0.25 pA.
    pub const y_half_least = 0.25;

    /// The box as it is marked now: left, top, right, bottom in pixels, within the
    /// panel's width and (on the current) the plot's height; null: too small to be one.
    fn boxMarked(self: *const Patch, from: [2]f32, on_current: bool, cur: Box) ?[4]f32 {
        const least = timezoom.TimeZoom.drag_least_px;
        const x0 = std.math.clamp(@min(from[0], self.mouse[0]), cur[0], cur[0] + cur[2]);
        const x1 = std.math.clamp(@max(from[0], self.mouse[0]), cur[0], cur[0] + cur[2]);
        if (x1 - x0 < least or cur[2] <= 0) return null;
        if (!on_current) return .{ x0, 0, x1, 0 };
        const plot = self.steps_plot;
        if (plot.bottom <= plot.top) return null;
        const y0 = std.math.clamp(@min(from[1], self.mouse[1]), plot.top, plot.bottom);
        const y1 = std.math.clamp(@max(from[1], self.mouse[1]), plot.top, plot.bottom);
        if (y1 - y0 < least) return null;
        return .{ x0, y0, x1, y1 };
    }

    /// The sealing screen, or the sweeps of the last protocol.
    pub fn setView(self: *Patch, view: Screen) void {
        self.view = view;
    }

    fn makeMeter(self: *const Patch, period: usize) !testpulse.Meter {
        return testpulse.Meter.init(self.gpa, .{
            .settings = .{ .sample_rate = self.o.sample_rate, .pa_per_count = self.o.pa_per_count, .mv_per_count = self.o.mv_per_count, .edge_offset = self.o.edge_offset, .negative = self.amplitude_mv < 0 },
            .period = period,
            .average = self.o.average,
            .channels = self.o.channels,
            .current_index = self.o.current_index,
            .command_index = self.o.command_index,
        });
    }

    fn freeBuffers(self: *Patch) void {
        self.gpa.free(self.buf_cur);
        self.gpa.free(self.buf_cmd);
        self.gpa.free(self.sweeps);
        self.gpa.free(self.mean);
        self.gpa.free(self.command);
    }

    fn makeBuffers(self: *Patch, period: usize) !void {
        const gpa = self.gpa;
        const cur = try gpa.alloc(i16, 3 * period);
        errdefer gpa.free(cur);
        const cmd = try gpa.alloc(i16, 3 * period);
        errdefer gpa.free(cmd);
        const sweeps = try gpa.alloc(f32, sweeps_shown * period);
        errdefer gpa.free(sweeps);
        const mean = try gpa.alloc(f32, period);
        errdefer gpa.free(mean);
        const command = try gpa.alloc(f32, period);
        self.freeBuffers();
        self.buf_cur = cur;
        self.buf_cmd = cmd;
        self.sweeps = sweeps;
        self.mean = mean;
        self.command = command;
        @memset(command, 0);
        self.period = period;
        self.pre = period / 4;
        self.len = 0;
        self.buf_first = self.next;
        self.sweep_count = 0;
        self.sweep_head = 0;
    }

    // ---- What the user asks for ----

    /// The pulse command that the present settings are.
    fn wanted(self: *const Patch) dimna.types.PulseCommand {
        return .{ .on = self.on, .amplitude_mv = self.amplitude_mv, .period_ms = 2 * self.duration_ms };
    }

    /// Stop all stimulation (F12, and the button in the top bar): the test pulse off. Asked
    /// for again every time, whatever this file believes is playing.
    pub fn stopAll(self: *Patch) void {
        self.on = false;
        self.killed = true;
        self.request = .{ .on = false, .kill = true };
    }

    pub fn setOn(self: *Patch, on: bool) void {
        self.pulse_note_len = 0;
        // With a [multiclamp] table: on only while the amplifier says voltage clamp.
        if (on and !self.on) {
            var why_buf: [300]u8 = undefined;
            if (self.outputRefusal(&why_buf)) |why| {
                self.setPulseNote("pulse not switched on: {s}", .{why});
                log.warn("test pulse not switched on: {s}", .{why});
                return;
            }
        }
        self.on = on;
        // The pulse is looked at on the sealing screen. (Switched on, it ends a protocol
        // that is running: the 1401's source sees to that, and says so.)
        if (on) self.view = .sealing;
        if (on) self.pulse_was_on = false;
        if (on) self.killed = false;
        self.request = if (on) self.wanted() else .{ .on = false };
    }

    /// What the 1401's source says of the requests: how many it has dealt with, about
    /// which sample was being taken when it finished the last, and the sample its periods
    /// count from. Called every turn.
    pub fn applied(self: *Patch, count: u32, sample: i64, origin: i64) void {
        if (origin != self.origin) {
            self.origin = origin;
            self.len = 0;
            self.buf_first = self.next;
        }
        if (count == self.seen) return;
        self.seen = count;
        // The host's clock places the change to a few ms: 20 ms more.
        self.clean_from = sample + @as(i64, @intFromFloat(0.02 * self.o.sample_rate));
        self.settling = true;
    }

    /// The pulse is off without having been asked off here (acquisition was restarted
    /// after a read error, which never starts an output again).
    pub fn pulseStopped(self: *Patch) void {
        self.on = false;
        self.killed = false;
        self.request = null;
    }

    /// The largest step the DAC's limit allows, of either sign, in whole mV at the cell:
    /// `dac_limit_mv` (mV at the DAC) times `command_mv_per_v` (mV at the cell for a volt
    /// at the DAC). 500 mV at 20 mV/V: 10 mV.
    pub fn maxAmplitude(self: *const Patch) f64 {
        return @floor(@as(f64, @floatFromInt(self.o.dac_limit_mv)) / 1000 * self.o.command_mv_per_v + 1e-9);
    }

    /// A whole mV up or down, from minus the most to plus the most. Not 0: from +1 a
    /// step down is -1, and from -1 a step up is +1 (off is the off button's).
    pub fn stepAmplitude(self: *Patch, by: i32) void {
        const most = self.maxAmplitude();
        if (most < 1 or by == 0) return;
        var to = @round(self.amplitude_mv) + @as(f64, @floatFromInt(by));
        if (to == 0) to = if (by > 0) 1 else -1;
        to = std.math.clamp(to, -most, most);
        if (to == self.amplitude_mv) return;
        self.amplitude_mv = to;
        if (self.on) self.request = self.wanted();
    }

    fn durationPlayable(self: *const Patch, ms: f64) bool {
        const points = testpulse.periodSamples(2 * ms, self.o.sample_rate, dimna.ced1401.max_wave_samples) orelse return false;
        return self.o.region_samples == 0 or self.o.region_samples % points == 0;
    }

    pub fn stepDuration(self: *Patch, by: i32) void {
        // The next of the list above or below the present one that the 1401 can play.
        var best: ?f64 = null;
        for (durations_ms) |d| {
            if (!self.durationPlayable(d)) continue;
            if (by > 0 and d > self.duration_ms + 1e-9 and (best == null or d < best.?)) best = d;
            if (by < 0 and d < self.duration_ms - 1e-9 and (best == null or d > best.?)) best = d;
        }
        const to = best orelse return;
        const period: usize = @intFromFloat(@round(2 * to / 1000 * self.o.sample_rate));
        var meter = self.makeMeter(period) catch return;
        self.makeBuffers(period) catch {
            meter.deinit(self.gpa);
            return;
        };
        self.meter.deinit(self.gpa);
        self.meter = meter;
        self.duration_ms = to;
        self.result = null;
        if (self.on) self.request = self.wanted();
    }

    /// How many pulses are overlaid under their mean.
    pub fn overlayCount(self: *const Patch) usize {
        return self.overlay orelse overlayDefault(self.duration_ms);
    }

    /// The next choice down or up of `overlay_choices`. From then on it is the user's:
    /// the duration no longer changes it. At either end nothing changes, and nothing is
    /// chosen. Of the display only: asks nothing of the 1401.
    pub fn stepOverlay(self: *Patch, by: i32) void {
        const now = self.overlayCount();
        var best: ?usize = null;
        for (overlay_choices) |c| {
            if (by > 0 and c > now and (best == null or c < best.?)) best = c;
            if (by < 0 and c < now and (best == null or c > best.?)) best = c;
        }
        if (best) |to| self.overlay = to;
    }

    /// The stage the experimenter says the pipette is at, and a note of it with the value
    /// of the moment (none when there is none).
    pub fn setStage(self: *Patch, stage: Stage) void {
        self.stage = stage;
        self.view = .sealing;
        var value_buf: [40]u8 = undefined;
        const r = self.result;
        var w: std.Io.Writer = .fixed(&self.note_buf);
        switch (stage) {
            .bath => {
                w.writeAll("in bath") catch {};
                if (measured(r)) |m| w.print(" {s}", .{fmtOhmsAscii(&value_buf, m.resistance_mohm)}) catch {};
            },
            .seal => w.writeAll("on the cell") catch {},
            .whole_cell => {
                w.writeAll("whole cell") catch {};
                if (fitted(r)) |m| w.print(" Ra {s}", .{fmtOhmsAscii(&value_buf, m.access_mohm)}) catch {};
            },
        }
        self.note_len = w.buffered().len;
        if (stage == .bath) {
            if (measured(r)) |m| self.pipette_mohm = m.resistance_mohm;
        }
    }

    pub fn takeRequest(self: *Patch) ?dimna.types.PulseCommand {
        defer self.request = null;
        if (self.request != null) self.sent +%= 1;
        return self.request;
    }

    /// What was pressed in the second row or in the notes, as the control window's edit
    /// of the same thing (Record, Stop recording, a preset): main.zig handles it where
    /// it handles those. One at a time, until null.
    pub fn takeEdit(self: *Patch) ?control.Edit {
        if (self.record_ask) |on| {
            self.record_ask = null;
            return .{ .record = on };
        }
        if (self.preset_ask) |n| {
            self.preset_ask = null;
            return .{ .note_preset = n };
        }
        return null;
    }

    /// The button that opens a note was pressed (as / is), once.
    pub fn takeNoteOpen(self: *Patch) bool {
        defer self.note_open_ask = false;
        return self.note_open_ask;
    }

    /// The note a stage button wrote, once.
    pub fn takeNote(self: *Patch) ?[]const u8 {
        if (self.note_len == 0) return null;
        defer self.note_len = 0;
        return self.note_buf[0..self.note_len];
    }

    /// F12 among this turn's keys stops all stimulation, and is taken out of them. For
    /// main.zig to call before anything else looks at the keys (the notes above all,
    /// which take every key while one is typed).
    pub fn takeStopKey(self: *Patch, in: *Input) void {
        var kept: usize = 0;
        for (in.keys[0..in.num_keys]) |k| {
            if (k.isNamed(.f12)) self.stopAll() else {
                in.keys[kept] = k;
                kept += 1;
            }
        }
        in.num_keys = kept;
    }

    /// The pointer is over the Cell column: its keys act.
    pub fn cellFocused(self: *const Patch) bool {
        return inBox(self.cell_box, self.mouse);
    }

    /// This turn's input. `px`, `py`: the pointer, in pixels of the display. F12 is not
    /// handled here: main.zig takes it before anything else.
    pub fn input(self: *Patch, in: *const Input, px: f32, py: f32) void {
        self.mouse = .{ px, py };
        if (in.clicks > 0) {
            self.click = true;
            self.shift_click = in.shift and !in.ctrl and !in.alt;
        }
        if (in.middle_clicks > 0) self.middle_click = true;
        self.right_down = in.right_down;
        if (in.right_clicks > 0) self.right_click = true;
        self.shift_held = in.shift;
        self.middle_down = in.middle_down;
        self.left_down = in.left_down;
        // The wheel as the scrolling display has it: Alt the time base, Ctrl+Shift or a
        // scroll that is mostly sideways along in time, else the scale.
        const sideways = @abs(in.scroll_x) > @abs(in.scroll_y);
        if (in.alt) {
            self.time_wheel += @floatCast(in.scroll_x + in.scroll_y);
        } else if (in.ctrl and in.shift) {
            self.pan_wheel += @floatCast(in.scroll_x + in.scroll_y);
        } else if (sideways) {
            self.pan_wheel += @floatCast(in.scroll_x);
        } else self.wheel += @floatCast(in.scroll_y);
        if (in.pinch != 1 and in.pinch > 0) self.pinch *= @floatCast(in.pinch);
        if (in.ctrl or in.alt) return;
        // The stage keys write a note and change no output: they need no focus.
        for (in.keys[0..in.num_keys]) |k| {
            if (k.isNamed(.kp7)) self.setStage(.bath);
            if (k.isNamed(.kp8)) self.setStage(.seal);
            if (k.isNamed(.kp9)) self.setStage(.whole_cell);
            // Run and Stop of the Protocol section, wherever the pointer is (not while
            // a note is typed: its keys never come here). Run is as the button is: it
            // does nothing while the protocol is refused or one is running.
            if (k.is('n') and !in.shift) self.runProtocol();
            if (k.is('m') and !in.shift) self.stopProtocol();
        }
        // With a protocol's sweeps shown , and . choose the bright one, wherever the
        // pointer is: of the display only, like the stage keys.
        if (self.view == .steps) {
            for (in.keys[0..in.num_keys]) |k| {
                if (k.is(',')) self.stepHighlight(-1);
                if (k.is('.')) self.stepHighlight(1);
                if (k.is('w') or k.isNamed(.backspace)) self.showTime(.whole);
                if (k.is('o')) self.showTime(.onset);
                if (k.is('t')) self.showTime(.offset);
                if (k.is('a')) self.allY();
                if (k.is('f')) self.fitY();
                if (k.is('u')) self.stepView(!in.shift);
                // A division up or down; a tenth of the time shown earlier or later.
                if (k.isNamed(.up)) self.panY(1);
                if (k.isNamed(.down)) self.panY(-1);
                if (self.family) |*f| {
                    if (k.isNamed(.left)) self.time.pan(-0.1, f.t.sweep());
                    if (k.isNamed(.right)) self.time.pan(0.1, f.t.sweep());
                }
            }
        }
        if (!self.cellFocused()) return;
        for (in.keys[0..in.num_keys]) |k| {
            if (k.is('p')) self.setOn(!self.on);
            if (k.is('[')) self.stepAmplitude(-1);
            if (k.is(']')) self.stepAmplitude(1);
            if (k.is('-')) self.stepDuration(-1);
            if (k.is('=')) self.stepDuration(1);
            if (self.view == .steps) continue;
            if (k.is(',')) self.stepOverlay(-1);
            if (k.is('.')) self.stepOverlay(1);
        }
    }

    // ---- The holding current ----
    //
    // The mean of the current channel while the command rests, for the band over the
    // panels. Which samples those are depends on what DAC 0 plays:
    //   - the test pulse: the quarter period before each step. `windowDone` takes the
    //     measurement's own (`Result.holding_pa`, of `average` pulses); until there is
    //     one after a change, `holdFromPulses` takes the same stretch of the pulses
    //     kept for the panel;
    //   - nothing: every sample, `holdAtRest`, over the last half second;
    //   - a protocol: the second half of the time before each sweep's step,
    //     `holdFromSweeps`, the stretch its steady current is measured against.
    // A value stays until the next of whichever kind: it is never a mix of two.

    /// pA for a volt at the ADC, as the samples are read now. 0: not known.
    fn paPerVolt(self: *const Patch) f64 {
        return if (self.o.adc_v_per_bit > 0) self.o.pa_per_count / self.o.adc_v_per_bit else 0;
    }

    /// The command is at rest and will stay so: no pulse, no protocol, none asked for
    /// and none being switched.
    fn atRest(self: *const Patch) bool {
        return !self.on and self.request == null and self.sent == self.seen and !self.settling and !self.protocolRunning() and self.proto_ask == null;
    }

    fn restClear(self: *Patch) void {
        self.rest = .{ .skip = @intFromFloat(@round(rest_skip_s * self.o.sample_rate)) };
    }

    /// With nothing playing: the frames' current, in blocks of a tenth of a second, and
    /// from every second block on (every block until there are five) the mean of the
    /// last five as the holding current. Anything playing, or about to: begun again.
    fn holdAtRest(self: *Patch, frames: []const i16, nch: usize) void {
        if (!self.atRest()) return self.restClear();
        const r = &self.rest;
        const block: usize = @max(1, @as(usize, @intFromFloat(@round(rest_block_s * self.o.sample_rate))));
        var i = self.o.current_index;
        while (i < frames.len) : (i += nch) {
            if (r.skip > 0) {
                r.skip -= 1;
                continue;
            }
            r.sum += frames[i];
            r.n += 1;
            if (r.n < block) continue;
            r.means[(r.head + r.count) % rest_blocks] = @as(f64, @floatFromInt(r.sum)) / @as(f64, @floatFromInt(r.n));
            if (r.count < rest_blocks) r.count += 1 else r.head = (r.head + 1) % rest_blocks;
            r.sum = 0;
            r.n = 0;
            r.total += 1;
            if (r.total > rest_blocks and r.total % 2 != 0) continue;
            var sum: f64 = 0;
            for (0..r.count) |k| sum += r.means[(r.head + k) % rest_blocks];
            self.setHold(.{ .pa = sum / @as(f64, @floatFromInt(r.count)) * self.o.pa_per_count, .pa_per_v = self.paPerVolt(), .source = .rest, .of = r.count });
        }
    }

    /// With the pulse on and nothing measured of it (just switched on, or changed, or
    /// no step on the command channel): the quarter period before the step of the
    /// pulses kept for the panel, those cut since the pulse was switched on, but for
    /// the two samples next to the step.
    fn holdFromPulses(self: *Patch) void {
        if (!self.on or measured(self.result) != null or self.pre < 4) return;
        const k = @min(self.pulses_on, self.sweep_count);
        if (k == 0) return;
        var sum: f64 = 0;
        for (self.sweep_count - k..self.sweep_count) |j| {
            const row = self.sweeps[((self.sweep_head + j) % sweeps_shown) * self.period ..][0 .. self.pre - 2];
            for (row) |v| sum += v;
        }
        self.setHold(.{ .pa = sum / @as(f64, @floatFromInt(k * (self.pre - 2))), .pa_per_v = self.paPerVolt(), .source = .pulse_kept, .of = k });
    }

    /// While a protocol plays: each sweep's current before its step, as soon as the
    /// step begins (`protocol.Sweep.baseline_pa`). A sweep with samples missing is
    /// passed over.
    fn holdFromSweeps(self: *Patch) void {
        const f = &(self.family orelse return);
        while (self.hold_sweeps_seen < f.begun) : (self.hold_sweeps_seen += 1) {
            const sw = &f.sweeps[self.hold_sweeps_seen];
            if (sw.baseline_known) {
                self.setHold(.{ .pa = sw.baseline_pa, .pa_per_v = if (self.o.adc_v_per_bit > 0) f.pa_per_count / self.o.adc_v_per_bit else 0, .source = .sweep, .of = self.hold_sweeps_seen });
            } else if (!sw.broken and sw.base[1] > sw.base[0]) return; // its step has not begun
        }
    }

    // ---- Samples in ----

    /// A block of frames as acquisition gave them, the first being sample `first`.
    pub fn feed(self: *Patch, first: i64, samples: []const i16, nch: usize) void {
        if (nch != self.o.channels or samples.len < nch) return;
        const n = samples.len / nch;
        if (first != self.next) {
            // A gap, or a new run: what is waiting does not join what comes. A new run
            // numbers its samples from 0 again: the strip's points are of another time.
            self.len = 0;
            self.buf_first = first;
            self.meter.reset();
            self.restClear();
            if (first < self.next) self.history_len = 0;
            if (first < self.next) self.hold = null;
            if (first < self.next) self.hold_recent_len = 0;
        }
        if (self.settling and self.sent == self.seen and first >= self.clean_from) {
            // Past the change: measured afresh from here, as a step of the sign it has
            // now (a step downwards begins with the command's falling edge).
            self.settling = false;
            self.meter.settings.negative = self.amplitude_mv < 0;
            self.meter.reset();
        }
        self.next = first + @as(i64, @intCast(n));
        if (self.family) |*f| _ = f.feed(first, samples[0 .. n * nch]);
        self.holdFromSweeps();
        self.meter.feed(samples[0 .. n * nch], self, windowDone);
        self.holdAtRest(samples[0 .. n * nch], nch);
        var i: usize = 0;
        while (i < n) {
            const take = @min(n - i, self.buf_cur.len - self.len);
            for (0..take) |k| {
                self.buf_cur[self.len + k] = samples[(i + k) * nch + self.o.current_index];
                self.buf_cmd[self.len + k] = samples[(i + k) * nch + self.o.command_index];
            }
            self.len += take;
            i += take;
            self.findSweeps();
        }
    }

    /// Cuts the frames waiting into sweeps, one for each period of the 1401's, whether a
    /// pulse is in it or not: the periods count from `origin`, and a step shows `lag`
    /// samples after its period begins.
    fn findSweeps(self: *Patch) void {
        const period: i64 = @intCast(self.period);
        const pre: i64 = @intCast(self.pre);
        while (true) {
            // The first sweep that starts at or after the first frame waiting.
            const base = self.origin + self.lag - pre;
            const start = base + period * @divFloor(self.buf_first - base + period - 1, period);
            const skip: usize = @intCast(start - self.buf_first);
            if (skip + self.period > self.len) {
                self.dropFrames(@min(skip, self.len));
                return;
            }
            // A step that shows a sample early or late (the ADC reads the DAC a sample
            // after it moves, on the 1401): the sweeps follow it.
            if (self.on and !self.settling and self.sent == self.seen) {
                // Half the step, in counts; the step's sign taken out of the comparison.
                const sign: i32 = if (self.amplitude_mv < 0) -1 else 1;
                const mid: i32 = @intFromFloat(@max(4, @round(@abs(self.amplitude_mv) / 2 / self.o.mv_per_count)));
                const at = skip + self.pre;
                var d: i64 = -2;
                while (d <= 2) : (d += 1) {
                    const u: usize = @intCast(@as(i64, @intCast(at)) + d);
                    if (u >= 1 and sign * self.buf_cmd[u - 1] < mid and sign * self.buf_cmd[u] >= mid) break;
                }
                if (d != 0 and d <= 2) {
                    self.lag += d;
                    continue;
                }
            }
            self.addSweep(skip);
            self.dropFrames(skip + self.period);
        }
    }

    fn dropFrames(self: *Patch, n: usize) void {
        if (n == 0) return;
        std.mem.copyForwards(i16, self.buf_cur[0 .. self.len - n], self.buf_cur[n..self.len]);
        std.mem.copyForwards(i16, self.buf_cmd[0 .. self.len - n], self.buf_cmd[n..self.len]);
        self.len -= n;
        self.buf_first += @intCast(n);
    }

    fn addSweep(self: *Patch, start: usize) void {
        const slot = (self.sweep_head + self.sweep_count) % sweeps_shown;
        const row = self.sweeps[slot * self.period ..][0..self.period];
        for (row, self.command, self.buf_cur[start..][0..self.period], self.buf_cmd[start..][0..self.period]) |*pa, *mv, c, m| {
            pa.* = @floatCast(@as(f64, @floatFromInt(c)) * self.o.pa_per_count);
            mv.* = @floatCast(@as(f64, @floatFromInt(m)) * self.o.mv_per_count);
        }
        if (self.sweep_count < sweeps_shown) self.sweep_count += 1 else self.sweep_head = (self.sweep_head + 1) % sweeps_shown;
        self.pulses_on = if (self.on) self.pulses_on + 1 else 0;
        self.holdFromPulses();
        @memset(self.mean, 0);
        for (0..self.sweep_count) |k| {
            const s = self.sweeps[((self.sweep_head + k) % sweeps_shown) * self.period ..][0..self.period];
            for (self.mean, s) |*m, v| m.* += v;
        }
        const n: f32 = @floatFromInt(self.sweep_count);
        for (self.mean) |*m| m.* /= n;
    }

    fn windowDone(self: *Patch, meter: *const testpulse.Meter, from_meter: *const testpulse.Result) void {
        _ = meter;
        var taken = from_meter.*;
        // Switched off here: the window that was being averaged when the pulse stopped
        // holds some pulses and some flat periods, and measures neither.
        // The same of a change being made, and of the samples up to where it took effect.
        if (!self.on or self.settling or self.sent != self.seen) {
            taken.ok = false;
            taken.fit_ok = false;
        }
        const r = &taken;
        self.result = r.*;
        self.windows += 1;
        // The holding current with the pulse on: the current before the step, as the
        // resistance is measured against it.
        if (r.ok) self.setHold(.{ .pa = r.holding_pa, .pa_per_v = self.paPerVolt(), .source = .pulse, .of = self.o.average });
        const point: Point = .{ .sample = self.next, .mohm = if (r.ok) @floatCast(r.resistance_mohm) else std.math.nan(f32) };
        self.history[(self.history_head + self.history_len) % self.history.len] = point;
        if (self.history_len < self.history.len) self.history_len += 1 else self.history_head = (self.history_head + 1) % self.history.len;
        if (!r.ok) {
            self.rescaleFree();
        } else {
            if (self.stage == .bath) self.pipette_mohm = r.resistance_mohm;
            self.rescale(r);
        }
        if (self.log_windows) {
            if (!r.ok) {
                log.info("read-out at sample {d}: no pulse on the command channel", .{self.next});
            } else if (r.fit_ok) {
                log.info("read-out at sample {d}: R {d:.1} MOhm, Ra {d:.2} MOhm, Rm {d:.1} MOhm, Cm {d:.1} pF, tau {d:.3} ms, hold {d:.2} pA, step {d:.2} pA for {d:.3} mV, noise {d:.2} pA", .{
                    self.next, r.resistance_mohm, r.access_mohm, r.resistance_mohm - r.access_mohm, r.capacitance_pf, r.tau_ms, r.holding_pa, r.step_pa, r.step_mv, r.noise_pa,
                });
            } else log.info("read-out at sample {d}: R {d:.1} MOhm, no transient fitted, hold {d:.2} pA, step {d:.2} pA for {d:.3} mV, noise {d:.2} pA", .{
                self.next, r.resistance_mohm, r.holding_pa, r.step_pa, r.step_mv, r.noise_pa,
            });
        }
    }

    /// The current panel's scale from a measurement: the step and four times the noise of
    /// single pulses must fit in half the panel. It changes only when what is there no
    /// longer fits, or is more than five times too wide, so that it does not flicker.
    fn rescale(self: *Patch, r: *const testpulse.Result) void {
        self.centre_pa = r.holding_pa + r.step_pa / 2;
        const need = @max(1.5 * @abs(r.step_pa), 4 * r.noise_pa, 1);
        const have = stepValue(self.scale_step);
        if (need > have or need < have / 5) {
            var s: i32 = 0;
            while (stepValue(s) < need and s < 18) s += 1;
            self.scale_step = s;
        }
    }

    /// The scale with nothing measured (the pulse off): the newest sweep's mean in the
    /// middle, four times its spread in half the panel. Only ever wider by itself, or
    /// narrower when five times too wide.
    fn rescaleFree(self: *Patch) void {
        if (self.sweep_count == 0) return;
        const newest = self.sweeps[((self.sweep_head + self.sweep_count - 1) % sweeps_shown) * self.period ..][0..self.period];
        var sum: f64 = 0;
        for (newest) |v| sum += v;
        const mean = sum / @as(f64, @floatFromInt(newest.len));
        var sq: f64 = 0;
        for (newest) |v| sq += (v - mean) * (v - mean);
        const need = @max(4 * @sqrt(sq / @as(f64, @floatFromInt(newest.len))), 1);
        self.centre_pa = mean;
        const have = stepValue(self.scale_step);
        if (need > have or need < have / 5) {
            var st: i32 = 0;
            while (stepValue(st) < need and st < 18) st += 1;
            self.scale_step = st;
        }
    }

    /// Half the current panel's height, in pA.
    pub fn halfRange(self: *const Patch) f64 {
        return stepValue(std.math.clamp(self.scale_step + self.zoom, 0, 18));
    }

    // ---- Drawing ----

    /// Where the second of the two rows along the top has its buttons, for a text line
    /// of `line_h`: under the first row, and no higher than where an alarm's bar ends
    /// (the display draws it over the first row: the second stays in sight under it).
    fn secondRowY(line_h: f32) f32 {
        return @max(line_h + 26, alarmBarHeight(line_h));
    }

    /// The height of the two rows along the top.
    pub fn topHeight(line_h: f32) f32 {
        return secondRowY(line_h) + line_h + 8 + 6;
    }

    /// Everything but the stop button, which `drawStop` puts on top of whatever else the
    /// display draws over the top bar (an alarm). Acts on the press and the wheel that
    /// `input` kept. `newest`: the newest sample shown. Without a font: nothing.
    pub fn draw(self: *Patch, batch: *font.Batch, width: u32, height: u32, notes: *const notes_mod.Notes, newest: i64) void {
        const line_h = @round(batch.font.line_height);
        if (line_h <= 0) return;
        const w: f32 = @floatFromInt(width);
        const h: f32 = @floatFromInt(height);
        self.frame_h = h;
        const bar_h = topHeight(line_h);
        const col_x = @round(w * 0.66);
        const divider = colourOf(theme.panel_divider);

        self.drawTop(batch, w, line_h, notes);
        batch.rect(0, bar_h - 1, w, 1, divider);

        // The holding current and potential: a band over the panels, on either screen,
        // whatever the column folds.
        const hold_h = holdHeight(batch.font);
        self.drawHold(batch, .{ 0, bar_h, col_x, hold_h }, line_h);
        batch.rect(0, bar_h + hold_h - 1, col_x, 1, divider);

        // The three panels.
        const panels_y = bar_h + hold_h;
        const left_h = h - panels_y;
        const cur_h = @round(left_h * 0.46);
        const cmd_h = @round(left_h * 0.17);
        const current: Box = .{ 0, panels_y, col_x, cur_h };
        const command: Box = .{ 0, panels_y + cur_h, col_x, cmd_h };
        const strip: Box = .{ 0, panels_y + cur_h + cmd_h, col_x, left_h - cur_h - cmd_h };
        self.current_box = current;
        if (self.view == .steps) {
            // A protocol's sweeps: the current over the whole height but the command's.
            const steps_cmd_h = @round(left_h * 0.26);
            const cur: Box = .{ 0, panels_y, col_x, left_h - steps_cmd_h };
            const cmd: Box = .{ 0, panels_y + cur[3], col_x, steps_cmd_h };
            self.current_box = cur;
            self.steps_boxes = .{ cur, cmd };
            self.stepsBoxInput(cur, cmd);
            self.stepsYInput(cur, cmd);
            self.stepsTimeInput(cur, cmd);
            if (self.family != null) self.trackView();
            self.drawSteps(batch, cur, cmd, line_h);
            batch.rect(0, cmd[1], col_x, 1, divider);
            batch.rect(col_x, bar_h, 1, h - bar_h, divider);
            self.cell_box = .{ col_x + 1, bar_h, w - col_x - 1, h - bar_h };
            if (self.cellFocused()) batch.rect(col_x + 1, bar_h, w - col_x - 1, 3, colourOf(theme.target_bar));
            self.drawCell(batch, col_x + 1, bar_h, w, line_h, notes);
            self.click = false;
            self.wheel = 0;
            self.time_wheel = 0;
            self.pan_wheel = 0;
            self.pinch = 1;
            self.middle_click = false;
            self.right_click = false;
            return;
        }
        // The wheel over the current: its scale, a 1-2-5 step a click.
        if (self.wheel != 0 and inBox(current, self.mouse)) {
            self.zoom = std.math.clamp(self.zoom + @as(i32, if (self.wheel < 0) -1 else 1), -18, 18);
        }
        // Every quad of the frame goes into one batch, and one that is full drops what
        // comes after without a word: the single pulses are drawn in no more columns than
        // leave room for the rest (their mean, the command, the dashes of the scales,
        // the strip's points and all the text).
        const room = (batch.vertices.len - batch.len) / 6;
        const rest = 1500 + 3 * @as(usize, @intFromFloat(current[2]));
        self.sweep_cols = std.math.clamp((room -| rest) / sweeps_shown, 16, @min(1024, @as(usize, @intFromFloat(current[2]))));
        self.drawCurrent(batch, current, line_h);
        batch.rect(0, command[1], col_x, 1, divider);
        self.drawCommand(batch, command, line_h);
        batch.rect(0, strip[1], col_x, 1, divider);
        self.drawStrip(batch, strip, line_h, notes, newest);

        // The column.
        batch.rect(col_x, bar_h, 1, h - bar_h, divider);
        self.cell_box = .{ col_x + 1, bar_h, w - col_x - 1, h - bar_h };
        if (self.cellFocused()) batch.rect(col_x + 1, bar_h, w - col_x - 1, 3, colourOf(theme.target_bar));
        self.drawCell(batch, col_x + 1, bar_h, w, line_h, notes);
        self.click = false;
        self.wheel = 0;
        self.time_wheel = 0;
        self.pan_wheel = 0;
        self.pinch = 1;
        self.time.drag_from = null;
        self.grab = null;
        self.middle_click = false;
        self.right_click = false;
    }

    /// The height of the band of the holding current, under the two rows along the top
    /// and over the panels: a label, and under it a line of the large figures.
    pub fn holdHeight(face: *const font.Font) f32 {
        return @round(face.line_height) + 2 + @round(face.bigLineHeight()) + 12;
    }

    const HoldReading = struct {
        label: []const u8,
        value: ?f64,
        unit: []const u8,
        /// The value's units in a pA of the mean.
        per_pa: f64 = 1,
    };

    /// What the band's large number is, and what it is called. With the amplifier in
    /// voltage clamp, or nothing known of it, the holding current in pA: the mean of the
    /// current channel while the command rests. In current clamp or I=0, or with its
    /// primary output not a current, that mean is not a holding current: it is shown
    /// as what it is, the channel's mean, with the mode and the signal, in the primary
    /// output's own units where the amplifier says them.
    fn holdReading(self: *const Patch, buf: []u8) HoldReading {
        const a = &self.amp;
        const pa: ?f64 = if (self.hold) |h| h.pa else null;
        const holding: HoldReading = .{ .label = "holding current", .value = pa, .unit = "pA" };
        // Answering, or as it was last read.
        if (!a.has_state or !(a.link == .answering or a.link == .lost)) return holding;
        // The amplifier's word on the signal counts only where its primary output is
        // this channel.
        const primary_here = self.amp_expect.channel != null and self.amp_expect.channel.? == self.o.current_index;
        const scale = if (primary_here) a.state.primaryScale() else null;
        if (a.state.mode == .vc and (!primary_here or scale == null or scale.?.units == .pA)) return holding;
        var signal: [64]u8 = undefined;
        var w: std.Io.Writer = .fixed(buf);
        w.print("{s} mean \u{B7} {s}", .{ self.nameOf(0), a.state.mode.words() }) catch {};
        if (primary_here) w.print(" \u{B7} {s}", .{mc.valueText(&signal, &a.state, .primary_signal, .screen)}) catch {};
        const label = w.buffered();
        const h = self.hold orelse return .{ .label = label, .value = null, .unit = if (scale) |k| @tagName(k.units) else "pA" };
        // Back to volts at the ADC, and from there by the amplifier's scale; without
        // it, in the config's units.
        if (scale == null or !(h.pa_per_v > 0)) return .{ .label = label, .value = h.pa, .unit = "pA by the config" };
        return .{ .label = label, .value = h.pa / h.pa_per_v * scale.?.per_volt, .unit = @tagName(scale.?.units), .per_pa = scale.?.per_volt / h.pa_per_v };
    }

    /// A holding current measured anew: shown, and kept among the last for steadying
    /// the band's figure (`holdNumber`).
    fn setHold(self: *Patch, h: Hold) void {
        self.hold = h;
        if (self.hold_recent_len == hold_recent_n) {
            std.mem.copyForwards(f64, self.hold_recent[0 .. hold_recent_n - 1], self.hold_recent[1..]);
            self.hold_recent_len -= 1;
        }
        self.hold_recent[self.hold_recent_len] = h.pa;
        self.hold_recent_len += 1;
    }

    /// How far apart the band's last values are, as the standard deviation of one of
    /// them: the median of the differences between one and the next, over 0.954 (what
    /// that median is for values with a normal spread). A real change is one large
    /// difference among many and moves it little. 0: fewer than four values.
    fn holdSpread(self: *const Patch) f64 {
        const n = self.hold_recent_len;
        if (n < 4) return 0;
        var d: [hold_recent_n - 1]f64 = undefined;
        for (0..n - 1) |i| d[i] = @abs(self.hold_recent[i + 1] - self.hold_recent[i]);
        std.mem.sort(f64, d[0 .. n - 1], {}, std.sort.asc(f64));
        const m = n - 1;
        const median = if (m % 2 == 1) d[m / 2] else (d[m / 2 - 1] + d[m / 2]) / 2;
        return median / 0.954;
    }

    /// The median of the band's last three values (fewer, at first).
    fn holdMedian3(self: *const Patch) f64 {
        const n = self.hold_recent_len;
        const r = self.hold_recent[n - @min(n, 3) .. n];
        if (r.len < 3) return r[r.len - 1];
        return @max(@min(r[0], r[1]), @min(@max(r[0], r[1]), r[2]));
    }

    /// The mean as the band writes it: to 0.1 below 100, to 1 from there, steadied so
    /// that it does not flicker with the noise of the mean. With the pulse on (and in a
    /// protocol) the figure follows the median of the last three means; at rest, the
    /// newest (each is of the last half second already). It moves only when that is
    /// `hold_band_spreads` times the means' spread (`holdSpread`), and at least a last
    /// digit, from what is shown. On the rig the 25-pulse means spread by 0.08 to
    /// 0.13 pA, a last digit, and the figure moved nearly every half second; with these
    /// rules a figure of normal noise moves about once a minute. A newest mean six
    /// spreads or more from the figure is shown at once: a step of the holding (20 pA
    /// for 10 mV on the model cell) shows in part at the first mean after it and whole
    /// at the next, within a second with the pulse. A change smaller than three
    /// spreads is not shown until it grows.
    /// `reading`: the value in the band's units, and how many of them a pA is (the
    /// last values are kept in pA).
    fn holdNumber(self: *Patch, buf: []u8, reading: HoldReading) []const u8 {
        const unit = reading.unit;
        const k = reading.per_pa;
        const same_unit = std.mem.eql(u8, unit, self.hold_drawn_unit[0..self.hold_drawn_unit_len]);
        // The means of 25 pulses, or of sweeps, are each of their own samples: the
        // median of three. At rest each is of the last half second, taken five times a
        // second, and so already a mean over the last two: the newest.
        // A newest mean far from the figure (`hold_jump_spreads`) is a real change: it
        // is taken as it is, at once.
        const independent = if (self.hold) |h| h.source == .pulse or h.source == .sweep else false;
        const newest = reading.value.?;
        const spread = self.holdSpread() * @abs(k);
        var shown = self.hold_drawn orelse std.math.nan(f64);
        const step_newest: f64 = if (@abs(newest) < 99.95) 0.1 else 1;
        const jump = !std.math.isNan(shown) and !(@abs(newest - shown) < @max(step_newest, hold_jump_spreads * spread));
        const at = if (independent and !jump and self.hold_recent_len > 0 and std.math.isFinite(k)) self.holdMedian3() * k else newest;
        const step: f64 = if (@abs(at) < 99.95) 0.1 else 1;
        const band = @max(step, hold_band_spreads * spread);
        if (!same_unit or std.math.isNan(shown) or !(@abs(at - shown) < band)) shown = @round(at / step) * step;
        self.hold_drawn = shown;
        self.hold_drawn_unit_len = @min(unit.len, self.hold_drawn_unit.len);
        @memcpy(self.hold_drawn_unit[0..self.hold_drawn_unit_len], unit[0..self.hold_drawn_unit_len]);
        return if (@abs(shown) < 99.95)
            std.fmt.bufPrint(buf, "{d:.1}", .{unsigned0(shown, 0.05)}) catch ""
        else
            std.fmt.bufPrint(buf, "{d:.0}", .{shown}) catch "";
    }

    /// Whether the amplifier's meter of the potential is away from its holding, for
    /// the band to say so (`holdMeterDiffers`); every turn, with the amplifier as last
    /// read (`setAmplifier`). In voltage clamp with the command at rest (no pulse, no
    /// protocol), the two more than `holdMeterTolerance` apart for `hold_meter_s` of
    /// samples without a break. On the model cell the meter read the holding to within
    /// 1.5 % at six holdings; what it reads when the holding does not reach the cell, or
    /// with a pipette offset in the same DAC, was never captured.
    fn checkHoldMeter(self: *Patch) void {
        const m = &self.amp.meters;
        const holding = self.holdingNow();
        const differs = holding != null and m.valid and self.atRest() and @abs(m.v_mv - holding.?) > holdMeterTolerance(holding.?);
        if (!differs or (self.hold_differs_since != null and self.next < self.hold_differs_since.?)) {
            self.hold_differs_since = null;
            self.hold_differs = false;
            self.hold_logged = false;
            return;
        }
        const since = self.hold_differs_since orelse self.next;
        self.hold_differs_since = since;
        self.hold_differs = @as(f64, @floatFromInt(self.next - since)) >= hold_meter_s * self.o.sample_rate;
        if (self.hold_differs and !self.hold_logged) {
            self.hold_logged = true;
            log.warn("the amplifier's holding reads {d} mV and its meter {d:.1} mV, with nothing playing: the holding may not be what the cell sees (the holding's figure has the pipette offset in it). Check it at the amplifier", .{ holding.?, m.v_mv });
        }
    }

    /// The meter's potential in mV when the band is to say that it is not the holding
    /// (`checkHoldMeter`); null otherwise.
    fn holdMeterDiffers(self: *const Patch) ?f64 {
        return if (self.hold_differs and self.atRest() and self.amp.meters.valid) self.amp.meters.v_mv else null;
    }

    /// The band over the panels: the holding current, large, and beside it the holding
    /// potential as the amplifier has it, or that it is not known and why. Drawn on
    /// either screen, and no fold or lack of room takes it away.
    fn drawHold(self: *Patch, batch: *font.Batch, box: Box, line_h: f32) void {
        const f = batch.font;
        var bufs: [5][200]u8 = undefined;
        self.hold_box = box;
        const x0 = box[0] + 12;
        const right = box[0] + box[2] - 10;
        const y_label = box[1] + 6;
        const y_number = y_label + line_h + 2;
        const big_h = @round(f.bigLineHeight());
        const baseline = y_number + @round(if (f.has_big) f.big_ascent else f.ascent);
        // Where ordinary text stands on the large number's baseline.
        const y_text = baseline - @round(f.ascent);

        // The mean: its label, and the number with its unit.
        const reading = self.holdReading(&bufs[0]);
        const label_end = batch.text(x0, y_label, reading.label, theme.text_dim);
        var number_end = x0 + f.widthBig("-0000.0") + 6 + f.width(reading.unit);
        self.hold_text_len = 0;
        if (reading.value != null) {
            const figure = self.holdNumber(&bufs[1], reading);
            if (std.mem.eql(u8, reading.label, "holding current") and figure.len <= self.hold_text_buf.len) {
                @memcpy(self.hold_text_buf[0..figure.len], figure);
                self.hold_text_len = figure.len;
            }
            const after = batch.textBig(x0, y_number, figure, theme.text_bright);
            const end = batch.text(after + 6, y_text, reading.unit, theme.text_bright);
            self.hold_number_box = .{ x0, y_number, end - x0, big_h };
            number_end = @max(number_end, end);
        } else {
            self.hold_drawn = null;
            const end = batch.text(x0, y_text, "\u{2013}", theme.text_dim);
            self.hold_number_box = .{ x0, y_number, end - x0, big_h };
        }

        // The holding: a number where the amplifier gives one, else that there is none.
        const a = &self.amp;
        const x2 = @round(@max(label_end, number_end) + 28);
        var label: []const u8 = "holding potential";
        var number: ?[]const u8 = null;
        var unit: []const u8 = "mV";
        var plain: []const u8 = "not known";
        // What is said after it, in full or in short, whichever there is room for.
        var words: [2][]const u8 = .{ "", "" };
        var words_colour = theme.text_dim;
        const was: ?f64 = if (a.has_state and a.state.mode == .vc) a.state.holding() else null;
        switch (a.link) {
            .off => words = .{ "no amplifier is read: the config has no [multiclamp] table", "no amplifier is read" },
            .absent => words = .{ "no amplifier was found", "no amplifier" },
            .lost => words = .{
                if (was) |h| std.fmt.bufPrint(&bufs[2], "the amplifier is not answering (it was {d} mV)", .{@round(h * 10) / 10}) catch "" else "the amplifier is not answering",
                "amplifier not answering",
            },
            .answering => if (!a.has_state) {
                plain = "not known yet";
                words = .{ "the amplifier is being read", "" };
            } else switch (a.state.mode) {
                .vc => if (self.holdingNow()) |h| {
                    number = std.fmt.bufPrint(&bufs[2], "{d}", .{h}) catch "";
                    words = .{ "at the amplifier, pipette offset included", "at the amplifier" };
                } else {
                    words = .{ "the amplifier's scale for it was not read", "scale not read" };
                },
                .ic => {
                    label = "holding (current clamp)";
                    unit = "pA";
                    if (a.state.holding()) |h| {
                        number = std.fmt.bufPrint(&bufs[2], "{d}", .{@round(h * 10) / 10}) catch "";
                        words = .{ "injected, at the amplifier", "" };
                    } else words = .{ "its scale is known with the 500 M\u{3A9} resistor only", "scale not known" };
                },
                .i0 => {
                    label = "holding: none in I=0";
                    plain = "no command";
                },
            },
        }
        // Its meter is somewhere else than the holding: said in the words' place.
        if (self.holdMeterDiffers()) |meter_mv| {
            words = .{
                std.fmt.bufPrint(&bufs[3], "but its meter reads {d:.1} mV: the holding may not be applied", .{unsigned0(meter_mv, 0.05)}) catch "",
                std.fmt.bufPrint(&bufs[4], "meter {d:.1} mV: not applied?", .{unsigned0(meter_mv, 0.05)}) catch "",
            };
            words_colour = theme.text_warn;
        }
        const label2_end = batch.text(x2, y_label, label, theme.text_dim);
        var x = x2;
        if (number) |n| {
            x = batch.textMid(x2, baseline, n, theme.text_bright);
            x = batch.text(x + 5, y_text, unit, theme.text_bright) + 12;
        } else x = batch.text(x2, y_text, plain, theme.text_bright) + 10;
        for (words) |t| if (t.len > 0 and x + f.width(t) <= right) {
            _ = batch.text(x, y_text, t, words_colour);
            break;
        };

        // At the right, where the mean is from: left out where there is no room.
        const from: []const u8 = if (self.hold) |h| switch (h.source) {
            .pulse, .pulse_kept => std.fmt.bufPrint(&bufs[1], "before the pulse's step, {d} pulse{s}", .{ h.of, if (h.of == 1) "" else "s" }) catch "",
            .rest => std.fmt.bufPrint(&bufs[1], "mean of the last {d:.1} s", .{@as(f64, @floatFromInt(h.of)) * rest_block_s}) catch "",
            .sweep => std.fmt.bufPrint(&bufs[1], "before the step of sweep {d}", .{h.of + 1}) catch "",
        } else "not measured yet";
        const from_x = right - f.width(from);
        if (from_x >= label2_end + 16) _ = batch.text(from_x, y_label, from, theme.text_dim);
    }

    /// The two rows along the top, but for the stop button (`drawStop`).
    fn drawTop(self: *Patch, batch: *font.Batch, w: f32, line_h: f32, notes: *const notes_mod.Notes) void {
        var buf: [320]u8 = undefined;
        // The first row: dimna, and what it is connected to, up to the stop button.
        const x = batch.text(12, 10, "dimna", theme.text_bright) + 10;
        const stop_x = w - (@round(batch.font.width(stop_label)) + 28) - 8;
        _ = batch.text(x, 10, self.instrumentText(&buf, batch.font, stop_x - 16 - x), theme.text_dim);

        // The second row: Record, the recording's state, and Notes at the right.
        var ui: ui_mod.Ui = .{
            .batch = batch,
            .mouse_x = self.mouse[0],
            .mouse_y = self.mouse[1],
            .clicked = self.click,
            .wheel = 0,
            .left = 12,
            .x = 12,
            .y = secondRowY(line_h),
            .width = w,
        };
        const rec = &self.rec;
        self.record_box = @splat(0);
        switch (rec.state) {
            .idle, .failed, .recording => {
                const on = rec.state == .recording;
                const label = if (on) i18n.text(.btn_stop_recording) else i18n.text(.btn_record);
                self.record_box = .{ ui.x, ui.y, @round(batch.font.width(label)) + 18, line_h + 8 };
                if (ui.button(label, on)) self.record_ask = !on;
            },
            // Being finished: nothing to press until it is.
            .stopping => {},
        }
        const text_x = ui.x + 6;
        // Notes, at the right; beside it, that one is being typed.
        var label_buf: [64]u8 = undefined;
        const notes_label = std.fmt.bufPrint(&label_buf, "{s} {s}", .{ if (self.notes_open) "\u{25BE}" else "\u{25B8}", i18n.text(.section_notes) }) catch "";
        const notes_w = @round(batch.font.width(notes_label)) + 18;
        self.notes_box = .{ w - notes_w - 8, ui.y, notes_w, line_h + 8 };
        ui.x = self.notes_box[0];
        if (ui.heading(i18n.text(.section_notes), self.notes_open)) self.notes_open = !self.notes_open;
        var limit = self.notes_box[0] - 16;
        if (notes.editing) {
            const typing = i18n.text(.notes_typing);
            const tw = batch.font.width(typing);
            if (limit - tw > text_x) {
                limit -= tw;
                _ = batch.text(limit, ui.y + 4, typing, theme.note_draft_text);
                limit -= 16;
            }
        }

        // The recording's state, as the control window words it, in one line: what does
        // not fit before Notes is left out, from the end.
        const Part = struct { text: []const u8, colour: Colour };
        var parts: [5]Part = undefined;
        var n: usize = 0;
        var clock_buf: [16]u8 = undefined;
        var bufs: [3][200]u8 = undefined;
        switch (rec.state) {
            .recording, .stopping => {
                if (rec.state == .stopping) {
                    parts[n] = .{ .text = i18n.text(.rec_finishing), .colour = theme.text_dim };
                    n += 1;
                }
                parts[n] = .{ .text = i18n.fmt(&bufs[0], .readout_rec, .{ .clock = control.fmtClock(&clock_buf, rec.seconds) }), .colour = theme.text_rec };
                parts[n + 1] = .{ .text = i18n.fmt(&bufs[1], .rec_disk_behind, .{ .behind = rec.behind_s }), .colour = if (rec.behind_s > 1.0) theme.text_warn else theme.text_dim };
                parts[n + 2] = if (rec.gaps > 0)
                    .{ .text = i18n.count(&bufs[2], "rec_gaps", rec.gaps, .{ .gaps = rec.gaps }), .colour = theme.text_warn }
                else
                    .{ .text = "no gaps", .colour = theme.text_dim };
                n += 3;
            },
            .failed => {
                parts[0] = .{ .text = i18n.text(.rec_failed), .colour = theme.text_warn };
                n = 1;
                if (rec.note_len > 0) {
                    parts[1] = .{ .text = rec.note(), .colour = theme.text_warn };
                    n = 2;
                }
            },
            .idle => {
                parts[0] = .{ .text = i18n.text(.rec_idle), .colour = theme.text_dim };
                n = 1;
            },
        }
        if (control.diskLine(&buf, rec)) |line| {
            parts[n] = .{ .text = line.text, .colour = switch (line.level) {
                .dim => theme.text_dim,
                .warn => theme.text_warn,
                .alarm => theme.text_rec,
            } };
            n += 1;
        }
        // How the last recording ended (where it was saved), while there is no other.
        if (rec.state == .idle and rec.note_len > 0) {
            parts[n] = .{ .text = rec.note(), .colour = theme.text_dim };
            n += 1;
        }
        var at = text_x;
        for (parts[0..n], 0..) |part, k| {
            const sep_w = if (k == 0) 0 else batch.font.width(instrument_separator);
            if (at + sep_w + batch.font.width(part.text) > limit) break;
            if (k > 0) at = batch.text(at, ui.y + 4, instrument_separator, theme.text_dim);
            at = batch.text(at, ui.y + 4, part.text, part.colour);
        }
        self.row_text_end = at;
    }

    /// The patch display's keys, over its middle (`?`): in English only. Under them what
    /// the rows along the top leave out: the time across the two upper panels, and with
    /// `fps` the frames drawn a second and how far behind acquisition they are.
    pub fn drawHelp(self: *const Patch, batch: *font.Batch, width: u32, height: u32, fps: ?u64, latency_ms: f64) void {
        const line_h = @round(batch.font.line_height);
        const pad: f32 = 12;
        var facts_buf: [2][96]u8 = undefined;
        const facts = [2][2][]const u8{
            .{ "time base", std.fmt.bufPrint(&facts_buf[0], "{d} ms across the current and the command ({d} ms before the step to {d} after)", .{ 2 * self.duration_ms, self.duration_ms / 2, self.duration_ms * 1.5 }) catch "" },
            .{ "frame rate", if (fps) |f| std.fmt.bufPrint(&facts_buf[1], "{d} frames a second, {d:.1} ms behind acquisition", .{ f, latency_ms }) catch "" else "not measured yet" },
        };
        var key_w: f32 = 0;
        var what_w: f32 = batch.font.width(help_title);
        for (help_keys ++ facts) |k| {
            key_w = @max(key_w, batch.font.width(k[0]));
            what_w = @max(what_w, batch.font.width(k[1]));
        }
        const w = key_w + 24 + what_w + 2 * pad;
        const h = @as(f32, @floatFromInt(help_keys.len + facts.len + 3)) * line_h + 2 * pad;
        const x0 = @round(@max(0, (@as(f32, @floatFromInt(width)) - w) / 2));
        const y0 = @round(@max(0, (@as(f32, @floatFromInt(height)) - h) / 2));
        batch.rect(x0, y0, w, h, theme.help_backing);
        _ = batch.text(x0 + pad, y0 + pad, help_title, theme.help_title);
        for (help_keys, 0..) |k, i| {
            const y = y0 + pad + @as(f32, @floatFromInt(i + 2)) * line_h;
            _ = batch.text(x0 + pad, y, k[0], theme.help_key);
            _ = batch.text(x0 + pad + key_w + 24, y, k[1], theme.help_text);
        }
        for (facts, 0..) |k, i| {
            const y = y0 + pad + @as(f32, @floatFromInt(help_keys.len + 3 + i)) * line_h;
            _ = batch.text(x0 + pad, y, k[0], theme.help_key);
            _ = batch.text(x0 + pad + key_w + 24, y, k[1], theme.help_text);
        }
    }

    /// The stop button, at the right of the first row. A press on it (kept by `input`,
    /// and looked at in `draw` before it forgets the press) stops the pulse.
    pub fn drawStop(self: *Patch, batch: *font.Batch, width: u32) void {
        const line_h = @round(batch.font.line_height);
        if (line_h <= 0) return;
        const label = stop_label;
        const bw = @round(batch.font.width(label)) + 28;
        const box: Box = .{ @as(f32, @floatFromInt(width)) - bw - 8, 5, bw, line_h + 10 };
        self.stop_box = box;
        const hot = inBox(box, self.mouse);
        batch.rect(box[0], box[1], box[2], box[3], if (hot) theme.stop_stimulation_hover else theme.stop_stimulation);
        _ = batch.text(box[0] + 14, box[1] + 5, label, theme.stop_stimulation_text);
    }

    /// A press on the stop button: looked for before `draw` acts on the press.
    fn stopPressed(self: *const Patch) bool {
        return self.click and inBox(self.stop_box, self.mouse);
    }

    fn drawCurrent(self: *Patch, batch: *font.Batch, r: Box, line_h: f32) void {
        const period: f32 = @floatFromInt(self.period);
        const x_edge = @round(r[0] + r[2] * @as(f32, @floatFromInt(self.pre)) / period);
        const x_end = @round(r[0] + r[2] * @as(f32, @floatFromInt(self.pre + self.period / 2)) / period);
        // The step: washed, with the line at its start.
        if (self.on) batch.rect(x_edge, r[1], x_end - x_edge, r[3], theme.tint_pulse);
        batch.rect(x_edge, r[1], 1, r[3], theme.trigger_line);

        const half = self.halfRange();
        const top = r[1] + line_h + 8;
        const bottom = r[1] + r[3] - line_h - 6;
        const view: View = .{ .x = r[0], .w = r[2], .top = top, .bottom = bottom, .centre = self.centre_pa, .half = half };
        // Eight divisions: a tick at each on the left edge.
        for (0..9) |k| {
            const y = @round(top + (bottom - top) * @as(f32, @floatFromInt(k)) / 8);
            batch.rect(r[0], y, 5, 1, theme.text_dim);
        }
        // The newest pulses under their mean, the oldest of them first and faintest.
        const shown = @min(self.overlayCount(), self.sweep_count);
        var dim = traceColour(0);
        for (self.sweep_count - shown..self.sweep_count) |k| {
            const s = self.sweeps[((self.sweep_head + k) % sweeps_shown) * self.period ..][0..self.period];
            dim[3] = overlayAlpha(self.sweep_count - 1 - k, shown);
            view.trace(batch, s, self.sweep_cols, 1, dim);
        }
        if (self.sweep_count > 0) view.trace(batch, self.mean, @intFromFloat(r[2]), 1.5, traceColour(0));

        // The levels before and during the step, and the step between them.
        var buf: [96]u8 = undefined;
        if (measured(self.result)) |m| {
            const y_hold = view.y(m.holding_pa);
            const y_step = view.y(m.holding_pa + m.step_pa);
            dashed(batch, r[0], r[2], y_hold, theme.text_dim);
            dashed(batch, r[0], r[2], y_step, theme.text_dim);
            // Each level's value on the side away from the other level: the step's above
            // its line when the step goes up, under it when it goes down.
            const up = m.step_pa >= 0;
            _ = batch.label(r[0] + 10, if (up) y_hold + 3 else y_hold - line_h - 3, std.fmt.bufPrint(&buf, "{d:.1} pA", .{unsigned0(m.holding_pa, 0.05)}) catch "", theme.text_dim);
            _ = batch.label(r[0] + 10, if (up) y_step - line_h - 3 else y_step + 3, std.fmt.bufPrint(&buf, "{d:.1} pA", .{unsigned0(m.holding_pa + m.step_pa, 0.05)}) catch "", theme.text_dim);
            const bx = @min(x_end + 24, r[0] + r[2] - 150);
            batch.rect(bx, @min(y_hold, y_step), 1, @abs(y_hold - y_step) + 1, theme.text_bright);
            _ = batch.label(bx + 8, (y_hold + y_step) / 2 - line_h / 2, std.fmt.bufPrint(&buf, "{d:.1} pA for {d:.2} mV", .{ m.step_pa, m.step_mv }) catch "", theme.text_bright);
        }

        // The title, and the time axis.
        var x = batch.label(r[0] + 10, r[1] + 5, self.nameOf(0), theme.text_bright) + 8;
        if (self.on) {
            x = batch.label(x, r[1] + 5, std.fmt.bufPrint(&buf, "test pulse {s}{d} mV, {d} ms, {d:.0} Hz", .{ plus(self.amplitude_mv), self.amplitude_mv, self.duration_ms, 500 / self.duration_ms }) catch "", theme.text_dim) + 8;
        } else x = batch.label(x, r[1] + 5, "test pulse off", theme.text_warn) + 8;
        x = batch.label(x, r[1] + 5, std.fmt.bufPrint(&buf, "{d} pA/div", .{half / 4}) catch "", theme.text_dim) + 8;
        if (self.sweep_count > 0) _ = batch.label(x, r[1] + 5, overlayText(&buf, shown, self.sweep_count), theme.text_dim);
        const y_axis = r[1] + r[3] - line_h - 3;
        _ = batch.label(r[0] + 10, y_axis, std.fmt.bufPrint(&buf, "-{d} ms", .{self.duration_ms / 2}) catch "", theme.text_dim);
        _ = batch.label(x_edge + 6, y_axis, "0", theme.text_dim);
        const last = std.fmt.bufPrint(&buf, "+{d} ms", .{self.duration_ms * 1.5}) catch "";
        _ = batch.label(r[0] + r[2] - batch.font.width(last) - 10, y_axis, last, theme.text_dim);
    }

    fn drawCommand(self: *Patch, batch: *font.Batch, r: Box, line_h: f32) void {
        const period: f32 = @floatFromInt(self.period);
        const x_edge = @round(r[0] + r[2] * @as(f32, @floatFromInt(self.pre)) / period);
        const x_end = @round(r[0] + r[2] * @as(f32, @floatFromInt(self.pre + self.period / 2)) / period);
        if (self.on) batch.rect(x_edge, r[1], x_end - x_edge, r[3], theme.tint_pulse);
        batch.rect(x_edge, r[1], 1, r[3], theme.trigger_line);
        // From half a step short of 0 to half a step beyond the step, whichever way it
        // goes: a step downwards hangs from 0 near the top.
        const amp = if (@abs(self.amplitude_mv) < 0.1) 0.1 else self.amplitude_mv;
        const down = amp < 0;
        const view: View = .{ .x = r[0], .w = r[2], .top = r[1] + line_h + 8, .bottom = r[1] + r[3] - 6, .centre = amp / 2, .half = @abs(amp) };
        if (self.sweep_count > 0) view.trace(batch, self.command, @intFromFloat(r[2]), 1.5, traceColour(1));
        var buf: [160]u8 = undefined;
        const x = batch.label(r[0] + 10, r[1] + 5, self.nameOf(1), theme.text_bright) + 8;
        // In current clamp or I=0 the amplifier takes no potential from the DAC: what is
        // drawn is only the DAC read back, in the config's mV (and dimna plays nothing).
        const a = &self.amp;
        const not_vc = a.has_state and (a.link == .answering or a.link == .lost) and a.state.mode != .vc;
        const caption = if (not_vc)
            std.fmt.bufPrint(&buf, "DAC 0 read back: the amplifier is in {s}, so it is no potential at the cell", .{a.state.mode.words()}) catch ""
        else
            "command at the cell, from the holding potential";
        _ = batch.label(x, r[1] + 5, caption, if (not_vc) theme.text_warn else theme.text_dim);
        _ = batch.label(r[0] + 10, if (down) view.y(0) + 3 else view.y(0) - line_h - 2, "0 mV", theme.text_dim);
        if (measured(self.result)) |m| {
            _ = batch.label(x_edge + 8, if (down) view.y(amp) - line_h - 3 else view.y(amp) + 3, std.fmt.bufPrint(&buf, "{s}{d:.2} mV", .{ plus(m.step_mv), m.step_mv }) catch "", theme.text_dim);
        }
    }

    /// The sweeps of the last protocol: the current in `r`, every sweep from its first
    /// sample, one bright and labelled and the rest dim; the command under it in `c`.
    fn drawSteps(self: *Patch, batch: *font.Batch, r: Box, c: Box, line_h: f32) void {
        var buf: [200]u8 = undefined;
        const fam = if (self.family) |*f| f else {
            const x = batch.label(r[0] + 10, r[1] + 5, self.nameOf(0), theme.text_bright) + 8;
            _ = batch.label(x, r[1] + 5, "no protocol has been run: Run, in the Protocol section", theme.text_dim);
            _ = batch.label(c[0] + 10, c[1] + 5, self.nameOf(1), theme.text_bright);
            return;
        };
        const t = fam.t;
        const len = t.sweep();
        const ms_per_sample = 1000 / self.o.sample_rate;
        // The time across both panels: the whole sweep, or the part chosen (`time`).
        const span = self.time.shown(len);
        const zoomed = self.time.zoomed();
        const edge_frac = self.time.fracOf(@floatFromInt(t.pre), len);
        const end_frac = self.time.fracOf(@floatFromInt(t.pre + t.step), len);
        for ([_]Box{ r, c }) |b| {
            const x_from = @round(b[0] + b[2] * @as(f32, @floatCast(std.math.clamp(edge_frac, 0, 1))));
            const x_to = @round(b[0] + b[2] * @as(f32, @floatCast(std.math.clamp(end_frac, 0, 1))));
            if (self.proto.state == .running and self.proto.run == self.family_run) batch.rect(x_from, b[1], x_to - x_from, b[3], theme.tint_pulse);
            // The step's start; and its end too, once the time is not the whole sweep's.
            if (edge_frac >= 0 and edge_frac <= 1) batch.rect(x_from, b[1], 1, b[3], theme.trigger_line);
            if (zoomed and end_frac >= 0 and end_frac <= 1) batch.rect(x_to, b[1], 1, b[3], theme.trigger_line);
        }
        // Where the labels that go with the step's start are put: at it, or at the
        // panel's left when it is not shown.
        const x_edge = @round(r[0] + r[2] * @as(f32, @floatCast(std.math.clamp(edge_frac, 0, 1))));
        const shown = self.shownSweep();

        // The current's scale: all that has come of every sweep fits, on a 1-2-5 step,
        // until the owner sets it (`stepsScale`); then it is the owner's.
        const y_scale = self.stepsScale();
        const half = y_scale.halfPa();
        const top = r[1] + 2 * line_h + 14;
        const bottom = r[1] + r[3] - line_h - 6;
        self.steps_plot = .{ .top = top, .bottom = bottom, .centre = y_scale.centre, .step = y_scale.step };
        const view: View = .{ .x = r[0], .w = r[2], .top = top, .bottom = bottom, .centre = y_scale.centre, .half = half };
        // About eight ticks over the panel, at round values (multiples of a 1-2-5 step),
        // wherever those fall: the middle of the panel is where the sweeps are, which is
        // seldom round (it was labelled 1448 pA). The pA at every other tick.
        {
            const tick = timezoom.tickStep(2 * half, 8);
            const places = timezoom.tickDecimals(tick);
            var n = @ceil((y_scale.centre - half) / tick - 1e-9);
            while (n * tick <= y_scale.centre + half + tick * 1e-9) : (n += 1) {
                const y = @round(view.y(n * tick));
                batch.rect(r[0], y, 5, 1, theme.text_dim);
                if (@mod(n, 2) != 0 or y - line_h - 1 < top - line_h) continue;
                _ = batch.label(r[0] + 8, y - line_h - 1, std.fmt.bufPrint(&buf, "{d:.[1]} pA", .{ if (n == 0) 0 else n * tick, places }) catch "", theme.text_dim);
            }
        }
        if (y_scale.centre - half < 0 and y_scale.centre + half > 0) dashed(batch, r[0], r[2], view.y(0), theme.rule);

        // The command's: from 0 to the furthest level either way, and a little more.
        const mv_lo = fam.command_range[0];
        const mv_hi = fam.command_range[1];
        const cview: View = .{ .x = c[0], .w = c[2], .top = c[1] + line_h + 10, .bottom = c[1] + c[3] - 8, .centre = (mv_lo + mv_hi) / 2, .half = @max((mv_hi - mv_lo) / 2 * 1.2, 0.1) };
        dashed(batch, c[0], c[2], cview.y(0), theme.rule);

        // The dim sweeps: all that have begun but the bright one; of more than
        // `dim_sweeps_shown`, every so-manyth. In no more columns than the batch has
        // room for, with all the rest of the frame.
        const begun = fam.begun;
        const stride = @max(1, (begun + dim_sweeps_shown - 1) / dim_sweeps_shown);
        const width: usize = @intFromFloat(r[2]);
        const room = (batch.vertices.len - batch.len) / 6;
        const rest = 2500 + 4 * width;
        const dims = @max(1, (begun + stride - 1) / stride);
        const cols = std.math.clamp((room -| rest) / (2 * dims), 16, @min(512, width));
        var dim = traceColour(0);
        dim[3] = 70;
        var cdim = traceColour(1);
        cdim[3] = 70;
        var k: usize = 0;
        while (k < begun) : (k += stride) {
            if (shown != null and k == shown.?) continue;
            _ = self.sweepTrace(batch, view, fam, k, false, span, cols, 1, dim);
            _ = self.sweepTrace(batch, cview, fam, k, true, span, cols, 1, cdim);
        }
        self.drawn = .{};
        if (shown) |sw| {
            self.drawn = self.sweepTrace(batch, view, fam, sw, false, span, width, 1.5, traceColour(0));
            _ = self.sweepTrace(batch, cview, fam, sw, true, span, width, 1.5, traceColour(1));
        }

        // The titles; the bright sweep's label; the time axis, from the step's start.
        var x = batch.label(r[0] + 10, r[1] + 5, self.nameOf(0), theme.text_bright) + 8;
        x = batch.label(x, r[1] + 5, std.fmt.bufPrint(&buf, "protocol \"{s}\"", .{self.family_p.name()}) catch "", theme.text_dim) + 8;
        // A scale a box set has no round division: what the panel spans is said.
        const scale_text = if (y_scale.half != null)
            std.fmt.bufPrint(&buf, "{d:.[1]} pA shown", .{ 2 * half, @as(usize, if (2 * half >= 100) 0 else if (2 * half >= 10) 1 else 2) }) catch ""
        else
            std.fmt.bufPrint(&buf, "{d} pA/div", .{half / 4}) catch "";
        x = batch.label(x, r[1] + 5, scale_text, theme.text_dim) + 8;
        if (begun > 0) _ = batch.label(x, r[1] + 5, std.fmt.bufPrint(&buf, "{d} of {d} sweeps", .{ begun, fam.sweeps.len }) catch "", theme.text_dim);
        // The levels: the potential the cell was held at, the command and the holding
        // together, where the holding is known for the whole family; else the command
        // alone, from the holding, and said so.
        const hold_mv = self.familyHoldingMv();
        var level_end: f32 = c[0];
        if (shown) |sw| {
            const sweep = &fam.sweeps[sw];
            const level = sweep.level_mv;
            var lv: [48]u8 = undefined;
            const level_text = levelText(&lv, level, hold_mv);
            // A segments family: which of the family it is (played shuffled, not its
            // place in the run), and what is measured, by the segment's name.
            var which_buf: [96]u8 = undefined;
            const which = if (self.family_p.kind == .segments) self.sweepWhich(&which_buf, fam, sw) else "";
            const text = if (sweep.measured)
                std.fmt.bufPrint(&buf, "sweep {d}{s}: {s}, {d:.1} pA", .{ sw + 1, which, level_text, unsigned0(sweep.steady_pa, 0.05) }) catch ""
            else
                std.fmt.bufPrint(&buf, "sweep {d}{s}: {s}{s}", .{ sw + 1, which, level_text, if (sweep.broken) ", samples missing" else "" }) catch "";
            _ = batch.label(r[0] + 10, r[1] + line_h + 9, text, theme.text_bright);
            // At the step's start; with that out of view, after the panel's title.
            const level_x = if (edge_frac >= 0 and edge_frac < 0.9) x_edge + 8 else c[0] + 10 + batch.font.width(self.nameOf(1)) + 12;
            level_end = batch.label(level_x, c[1] + 5, levelText(&lv, level, hold_mv), theme.text_bright);
        }
        const y_axis = r[1] + r[3] - line_h - 3;
        if (!zoomed) {
            _ = batch.label(r[0] + 10, y_axis, std.fmt.bufPrint(&buf, "-{d:.0} ms", .{@as(f64, @floatFromInt(t.pre)) * ms_per_sample}) catch "", theme.text_dim);
            _ = batch.label(x_edge + 6, y_axis, "0", theme.text_dim);
            const last = std.fmt.bufPrint(&buf, "+{d:.0} ms", .{@as(f64, @floatFromInt(t.step + t.post)) * ms_per_sample}) catch "";
            _ = batch.label(r[0] + r[2] - batch.font.width(last) - 10, y_axis, last, theme.text_dim);
        } else {
            // Ticks in ms from the step's start, 1, 2 or 5 of some power of ten apart,
            // with as many decimals as that needs; and what is shown, in words.
            const from_ms = (span[0] - @as(f64, @floatFromInt(t.pre))) * ms_per_sample;
            const width_ms = (span[1] - span[0]) * ms_per_sample;
            const step_ms = timezoom.tickStep(width_ms, @max(2, @floor(r[2] / 110)));
            const decimals = timezoom.tickDecimals(step_ms);
            var tick = @ceil(from_ms / step_ms - 1e-9);
            while (tick * step_ms <= from_ms + width_ms + step_ms * 1e-9) : (tick += 1) {
                const at = tick * step_ms;
                const tick_x = @round(r[0] + r[2] * @as(f32, @floatCast((at - from_ms) / width_ms)));
                batch.rect(tick_x, r[1] + r[3] - 5, 1, 5, theme.text_dim);
                batch.rect(tick_x, c[1] + c[3] - 5, 1, 5, theme.text_dim);
                const tick_text = std.fmt.bufPrint(&buf, "{d:.[1]}", .{ if (@abs(at) < step_ms / 2) 0 else at, decimals }) catch "";
                const tick_w = batch.font.width(tick_text);
                if (tick_x + 4 + tick_w < r[0] + r[2] - 4) _ = batch.label(tick_x + 4, y_axis, tick_text, theme.text_dim);
            }
            const places = @max(1, timezoom.tickDecimals(step_ms) + 1);
            const says = std.fmt.bufPrint(&buf, "{d:.[2]} ms shown, from {d:.[2]}   (w: the whole sweep)", .{ width_ms, if (@abs(from_ms) < 5e-7) 0 else from_ms, places }) catch "";
            _ = batch.label(r[0] + r[2] - batch.font.width(says) - 10, r[1] + line_h + 9, says, theme.text_dim);
        }
        // A box in progress: its outline, and its time and its pA.
        if (self.box) |b| if (self.boxMarked(b.from, b.on_current, r)) |m| {
            const panel = if (b.on_current) r else c;
            const y0 = if (b.on_current) m[1] else panel[1];
            const y1 = if (b.on_current) m[3] else panel[1] + panel[3];
            batch.rect(m[0], y0, m[2] - m[0], y1 - y0, theme.zoom_wash);
            for ([_]f32{ m[0], m[2] }) |edge| batch.rect(edge, y0, 1, y1 - y0, theme.text_bright);
            for ([_]f32{ y0, y1 }) |edge| batch.rect(m[0], edge, m[2] - m[0] + 1, 1, theme.text_bright);
            const span_ms = (self.time.sampleAt((m[2] - r[0]) / r[2], len) - self.time.sampleAt((m[0] - r[0]) / r[2], len)) * ms_per_sample;
            const t_places: usize = if (span_ms < 2) 3 else if (span_ms < 20) 2 else 1;
            var says: []const u8 = "";
            if (b.on_current) {
                const span_pa = @as(f64, (m[3] - m[1]) / (bottom - top)) * 2 * half;
                const p_places: usize = if (span_pa < 2) 2 else if (span_pa < 20) 1 else 0;
                says = std.fmt.bufPrint(&buf, "{d:.[2]} ms, {d:.[3]} pA", .{ span_ms, span_pa, t_places, p_places }) catch "";
            } else says = std.fmt.bufPrint(&buf, "{d:.[1]} ms", .{ span_ms, t_places }) catch "";
            // Above the box, or inside its top where there is no room above.
            const text_y = if (y0 - line_h - 3 >= panel[1] + line_h + 4) y0 - line_h - 3 else y0 + 3;
            const text_x = std.math.clamp(m[0] + 4, r[0] + 4, @max(r[0] + 4, r[0] + r[2] - batch.font.width(says) - 6));
            _ = batch.label(text_x, text_y, says, theme.text_bright);
        };
        // A drag in progress: what is marked, and its start, end and width.
        if (self.time.marked(self.mouse[0], r[0], r[2])) |px| {
            for ([_]Box{ r, c }) |b| {
                batch.rect(px[0], b[1], px[1] - px[0], b[3], theme.zoom_wash);
                batch.rect(px[0], b[1], 1, b[3], theme.text_bright);
                batch.rect(px[1], b[1], 1, b[3], theme.text_bright);
            }
            const a_ms = (self.time.sampleAt((px[0] - r[0]) / r[2], len) - @as(f64, @floatFromInt(t.pre))) * ms_per_sample;
            const b_ms = (self.time.sampleAt((px[1] - r[0]) / r[2], len) - @as(f64, @floatFromInt(t.pre))) * ms_per_sample;
            const places: usize = if (b_ms - a_ms < 2) 3 else if (b_ms - a_ms < 20) 2 else 1;
            const says = std.fmt.bufPrint(&buf, "{d:.[3]} to {d:.[3]} ms: {d:.[3]} ms", .{ a_ms, b_ms, b_ms - a_ms, places }) catch "";
            const text_w = batch.font.width(says);
            const tx = std.math.clamp(px[0] + 6, r[0] + 4, @max(r[0] + 4, r[0] + r[2] - text_w - 14));
            batch.rect(tx - 4, r[1] + 2 * line_h + 16, text_w + 8, line_h + 6, theme.zoom_label_back);
            _ = batch.label(tx, r[1] + 2 * line_h + 19, says, theme.text_bright);
        }
        const name_end = batch.label(c[0] + 10, c[1] + 5, self.nameOf(1), theme.text_bright);
        // What the command's levels are, at its top right: always said, in full where
        // it fits beside the name and the bright sweep's level.
        var says_buf: [160]u8 = undefined;
        const says = self.familyLevelsSay(&says_buf, false);
        const short = self.familyLevelsSay(&buf, true);
        const caption_room = c[0] + c[2] - 10 - (@max(name_end, level_end) + 20);
        const what = if (batch.font.width(says) <= caption_room) says else short;
        _ = batch.label(c[0] + c[2] - batch.font.width(what) - 10, c[1] + 5, what, if (hold_mv == null and self.family_hold != .unknown) theme.text_warn else theme.text_dim);
        // The holding's level, where the command is 0.
        var zero_buf: [48]u8 = undefined;
        _ = batch.label(c[0] + 10, cview.y(0) - line_h - 2, if (hold_mv) |h| levelText(&zero_buf, 0, h) else "0 mV", theme.text_dim);
    }

    /// What the levels of the family shown are, for the sweeps' screen: the potential
    /// at the cell (command and holding), or the command from the holding and why.
    /// `short`: in a few words, for a narrow panel.
    fn familyLevelsSay(self: *const Patch, buf: []u8, short: bool) []const u8 {
        return switch (self.family_hold) {
            .known => |h| std.fmt.bufPrint(buf, "{s}{s}{d} mV)", .{ if (short) "V (cmd + holding " else "V at the cell (command + holding ", plus(h), h }) catch "",
            .unknown => if (short) "command, from the holding" else "command, from the holding (the holding is not known)",
            .changed => |c| if (short)
                "command: the holding changed"
            else if (c.after_s == 0)
                std.fmt.bufPrint(buf, "command, from the holding (it changed in the run: {d} to {d} mV)", .{ c.from, c.to }) catch ""
            else
                std.fmt.bufPrint(buf, "command, from the holding (it changed in the run or in the {d:.1} s after it: {d} to {d} mV)", .{ c.after_s, c.from, c.to }) catch "",
            .lost => if (short) "command: holding not known" else "command, from the holding (the amplifier went silent or left VC in the run)",
        };
    }

    /// What has come of sweep `k` (its current in pA, or its command in mV) within the
    /// samples `span` (from a sweep's first; fractions of a sample at its ends), which
    /// are the view's whole width. Every sample of the family is there to draw (it is
    /// kept whole, `protocol.Family`): with no more samples than `cols`, each is a point
    /// and they are joined by straight lines, cut at the panel's sides; with at least 6
    /// pixels from one sample to the next each has a dot too. With more samples than
    /// that, columns from each one's least to its greatest. Nothing is made up between
    /// samples. Returns what was drawn.
    fn sweepTrace(self: *Patch, batch: *font.Batch, view: View, fam: *const protocol.Family, k: usize, command: bool, span: [2]f64, cols: usize, thick: f32, colour: Colour) @TypeOf(self.drawn) {
        const counts = if (command) fam.command(k) else fam.current(k);
        const none: @TypeOf(self.drawn) = .{};
        if (counts.len < 2 or !(span[1] > span[0])) return none;
        // The samples from the last at or before the left side to the first at or
        // after the right: the lines to them are cut at the sides.
        const first: usize = @intFromFloat(@max(0, @floor(span[0])));
        const last: usize = @min(counts.len - 1, @as(usize, @intFromFloat(@ceil(span[1]))));
        if (first >= last) return none;
        // The family's own scales: those of when it was played.
        const per: f64 = if (command) fam.mv_per_count else fam.pa_per_count;
        const values = self.scratch[0 .. last - first + 1];
        for (values, counts[first .. last + 1]) |*v, n| v.* = @floatCast(@as(f64, @floatFromInt(n)) * per);
        const px: f64 = view.w / (span[1] - span[0]);
        const x_first: f32 = view.x + @as(f32, @floatCast((@as(f64, @floatFromInt(first)) - span[0]) * px));
        const dx: f32 = @floatCast(px);
        var out: @TypeOf(self.drawn) = .{ .from = first, .to = last, .px_per_sample = dx };
        if (values.len <= @max(2, cols)) {
            out.joined = true;
            out.dots = dx >= dot_spacing_px;
            view.points(batch, values, x_first, dx, thick, colour, out.dots);
            return out;
        }
        var sub = view;
        sub.x = x_first;
        sub.w = dx * @as(f32, @floatFromInt(values.len));
        const part = sub.w / view.w;
        const most: usize = @max(2, @as(usize, @intFromFloat(@as(f32, @floatFromInt(cols)) * @min(1, part))));
        sub.trace(batch, values, most, thick, colour);
        return out;
    }

    /// The Protocol section of the column, from `ui`'s row down: the file chosen, what
    /// it plays, Run and Stop, how far the run is, which screen is shown, and the
    /// steady currents of the sweeps against their steps.
    fn drawProtocol(self: *Patch, ui: *ui_mod.Ui, batch: *font.Batch, x0: f32, right: f32, line_h: f32) void {
        var text: [460]u8 = undefined;
        batch.rect(x0 + 12, ui.y, right - x0 - 24, 1, theme.rule);
        ui.y += 10;
        ui.x = ui.left;
        ui.indent = 0;
        ui.text("Protocol", theme.text_dim);
        const lib = self.library;
        self.run_box = @splat(0);
        self.proto_stop_box = @splat(0);
        const entry = self.chosenEntry();
        if (entry) |e| {
            // Narrower in a narrow column, so that reload stays on the row.
            const rest = ui.x - ui.left + 2 * (@round(batch.font.width("-")) + 21) + 16 + @round(batch.font.width("reload")) + 21 + 20;
            const by = ui.stepper("", e.label(), std.math.clamp(right - x0 - 24 - rest, 60, 150));
            if (by != 0) self.chooseProtocol(by);
        }
        self.reload_box = .{ ui.x, ui.y, @round(batch.font.width("reload")) + 18, line_h + 8 };
        if (ui.button("reload", false)) {
            self.rescan();
            self.proto_message = .{};
        }
        ui.newline();
        const working = self.workingProtocol();
        const edited = self.protocolEdited();
        if (entry) |e| {
            if (e.usable) {
                var sum: [160]u8 = undefined;
                ui.text(protocol.summary(&sum, &working.?), theme.text_bright);
                if (edited) ui.text("edited", theme.text_warn);
            } else {
                ui.text(std.fmt.bufPrint(&text, "{s} cannot be run: {s}", .{ e.file(), e.message.get() }) catch "", theme.text_warn);
            }
        } else if (self.dir_len == 0) {
            ui.text("No protocols folder: there is no home folder to look in. Name one with protocol_dir in the config.", theme.text_warn);
        } else {
            ui.text(std.fmt.bufPrint(&text, "{s} {s}: put a protocol file there (examples/protocols/iv-steps.toml is one), then reload.", .{
                if (lib.missing) "There is no folder" else "No protocol file (*.toml) in", self.protocolDir(),
            }) catch "", theme.text_warn);
        }
        if (lib.more) ui.text(std.fmt.bufPrint(&text, "(only the first {d} files are listed)", .{lib.n}) catch "", theme.text_dim);
        ui.newline();
        // Steps in mV, and the amplifier says it is not in voltage clamp: said before
        // Run is pressed (Run asks the amplifier afresh, and is refused).
        if (self.proto_message.len == 0) if (self.ampModeWarning(&text)) |line| {
            ui.text(if (self.autoShown(.long_warnings)) line else "amplifier not in voltage clamp: Run refused", theme.text_warn);
            ui.newline();
        };

        const running = self.protocolRunning();
        var refusal: protocol.Message = .{};
        const refused = entry != null and entry.?.usable and self.protocolRefusal(&refusal);
        if (entry) |e| {
            // Run is flat and inert while the values are refused, or the file is not a
            // protocol; lit while one plays.
            self.run_box = .{ ui.x, ui.y, @round(batch.font.width("Run")) + 18, line_h + 8 };
            if (refused or !e.usable) ui.buttonOff("Run") else if (ui.button("Run", running)) self.runProtocol();
            self.proto_stop_box = .{ ui.x, ui.y, @round(batch.font.width("Stop")) + 18, line_h + 8 };
            if (running) {
                if (ui.button("Stop", false)) self.stopProtocol();
            } else ui.buttonOff("Stop");
            ui.text("n  m", theme.text_dim);
            ui.space(6);
        }
        const st = &self.proto;
        // The run told of is the last one's: named, when another protocol is chosen now.
        if (st.state != .idle and st.state != .refused) {
            if (entry) |e| if (!e.usable or !std.mem.eql(u8, e.request.p.name(), self.family_p.name())) {
                ui.text(std.fmt.bufPrint(&text, "{s}:", .{self.family_p.name()}) catch "", theme.text_dim);
            };
        }
        switch (st.state) {
            .running => ui.text(if (st.begun == 0)
                std.fmt.bufPrint(&text, "starting: {d} sweeps", .{st.sweeps}) catch ""
            else
                std.fmt.bufPrint(&text, "sweep {d} of {d}", .{ st.begun, st.sweeps }) catch "", theme.text_bright),
            .completed => ui.text(std.fmt.bufPrint(&text, "completed: {d} sweeps", .{st.sweeps}) catch "", theme.text_bright),
            .stopped => ui.text(std.fmt.bufPrint(&text, "stopped at sweep {d} of {d}: {s}", .{ st.begun, st.sweeps, st.reason.words() }) catch "", theme.text_warn),
            .idle, .refused => if (self.proto_waiting) ui.text("starting", theme.text_dim),
        }
        ui.newline();
        // What Run would refuse, as soon as a value makes it so; else what the last
        // press was told.
        if (refused and !running) {
            const why = refusal.get();
            const lead = "refused: ";
            ui.text(std.fmt.bufPrint(&text, "Run is off: {s}", .{if (std.mem.startsWith(u8, why, lead)) why[lead.len..] else why}) catch why, theme.text_warn);
            ui.newline();
        }
        if (self.proto_message.len > 0 and !(refused and std.mem.eql(u8, self.proto_message.get(), refusal.get()))) {
            const msg = self.proto_message.get();
            ui.text(if (self.autoShown(.long_warnings) or !std.mem.startsWith(u8, msg, "Run refused: ")) msg else "Run refused: see the log", theme.text_warn);
            ui.newline();
        }
        self.drawValues(ui, batch, line_h, working, edited, running);
        if (self.not_recording and (running or st.state == .completed or st.state == .stopped)) {
            ui.text(if (running) "NOT RECORDING: this run is not kept" else "not recording: that run was not kept", theme.text_warn);
            ui.newline();
        }
        // (With the Cell folded its one line says the pulse is off.)
        if (self.pulse_was_on and !self.on and self.cell_shown) {
            ui.text("the test pulse was on: it is off, until switched on", theme.text_dim);
            ui.newline();
        }

        // Which screen: back to the test pulse's, or the sweeps again.
        ui.text("show", theme.text_dim);
        for ([_]Screen{ .sealing, .steps }, [_][]const u8{ "test pulse", "sweeps" }, &self.view_boxes) |screen, label, *box| {
            box.* = .{ ui.x, ui.y, @round(batch.font.width(label)) + 18, line_h + 8 };
            if (ui.button(label, self.view == screen)) self.setView(screen);
        }
        const hints = self.autoShown(.hints);
        if (self.view == .steps and hints) ui.text(",  .  the sweep before / after", theme.text_dim);
        ui.newline();
        // The sweeps' time: all of it, or closely about the step's start or its end.
        if (self.view == .steps and self.family != null) {
            ui.text("time", theme.text_dim);
            const now = self.timeShown();
            for ([_]TimePart{ .whole, .onset, .offset }, [_][]const u8{ "whole", "onset", "offset" }, &self.time_boxes) |part, label, *box| {
                box.* = .{ ui.x, ui.y, @round(batch.font.width(label)) + 18, line_h + 8 };
                if (ui.button(label, now != null and now.? == part)) self.showTime(part);
            }
            if (hints) {
                ui.text("w  o  t   or drag across the sweeps", theme.text_dim);
                ui.newline();
            } else ui.space(8);
            // The current's scale: every sample of every sweep in view again, or what
            // is shown of the bright sweep fitted once.
            ui.text("pA", theme.text_dim);
            for ([_][]const u8{ "all", "fit" }, &self.y_boxes, 0..) |label, *box, which| {
                box.* = .{ ui.x, ui.y, @round(batch.font.width(label)) + 18, line_h + 8 };
                if (ui.button(label, which == 0 and self.steps_y == null)) {
                    if (which == 0) self.allY() else self.fitY();
                }
            }
            if (hints) ui.text("a  f   wheel, and the middle button to move", theme.text_dim);
            ui.newline();
        } else {
            self.time_boxes = @splat(@splat(0));
            self.y_boxes = @splat(@splat(0));
        }
        self.iv_box = @splat(0);
        self.plot_shown = false;
        if (self.family) |*fam| {
            self.plot_shown = self.foldShown(self.iv_fold, .plot);
            self.iv_box = .{ ui.x, ui.y, @round(batch.font.width("\u{25BE} I-V")) + 18, line_h + 8 };
            if (ui.heading("I-V", self.plot_shown)) self.iv_fold = if (self.plot_shown) .closed else .open;
            if (!self.plot_shown) {
                // Closed, the slope still shows.
                var ohm_buf: [40]u8 = undefined;
                if (fam.fit()) |f| ui.text(std.fmt.bufPrint(&text, "slope {s}", .{if (f.mohm) |m| fmtOhms(&ohm_buf, m) else "not a resistance"}) catch "", theme.text_bright) else if (!fam.iv) ui.text("none: no level changes", theme.text_dim);
                ui.newline();
            } else {
                ui.newline();
                ui.y = self.drawIv(batch, fam, ui.left, ui.y, right - x0 - 24, line_h) + 6;
                ui.x = ui.left;
            }
        }
    }

    /// The chosen protocol's values, each with a button down and up (the wheel over it
    /// does the same; Shift makes the step larger) and typed after a press on the
    /// number. A changed value is amber with the file's beside it. While a run plays
    /// they are drawn flat and take nothing.
    fn drawValues(self: *Patch, ui: *ui_mod.Ui, batch: *font.Batch, line_h: f32, working: ?protocol.Protocol, edited: bool, running: bool) void {
        var text: [200]u8 = undefined;
        self.values_box = @splat(0);
        self.revert_box = @splat(0);
        self.field_boxes = @splat(@splat(@splat(0)));
        self.value_boxes = @splat(@splat(0));
        self.values_shown = false;
        const w = working orelse {
            self.typing = null;
            return;
        };
        const entry = self.chosenEntry().?;
        const file_p = entry.request.p;
        const open = self.foldShown(self.values_fold, .values);
        self.values_shown = open;
        self.prepost_shown = open and self.autoShown(.prepost);
        // A click anywhere but on the number being typed leaves it as it was.
        if (self.typing) |f| {
            if (ui.clicked and !inBox(self.value_boxes[@backingInt(f)], .{ ui.mouse_x, ui.mouse_y })) self.typing = null;
            if (running or !open or (!self.prepost_shown and (f == .pre_ms or f == .post_ms))) self.typing = null;
        }
        const was_boxes = self.value_boxes;
        self.value_boxes = @splat(@splat(0));
        _ = was_boxes;
        self.values_box = .{ ui.x, ui.y, @round(batch.font.width("\u{25BE} values")) + 18, line_h + 8 };
        if (ui.heading("values", open)) self.values_fold = if (open) .closed else .open;
        if (edited) {
            // Back to the file: its name and what it says, dim beside the button.
            self.revert_box = .{ ui.x, ui.y, @round(batch.font.width("revert")) + 18, line_h + 8 };
            if (running) ui.buttonOff("revert") else if (ui.button("revert", false)) self.revertProtocol();
            var sum: [160]u8 = undefined;
            var w_text: std.Io.Writer = .fixed(&text);
            // (Only its name where the column is short of room: the amber values are
            // the changed ones.)
            if (self.autoShown(.prepost)) {
                w_text.print("to {s}: {s}", .{ entry.file(), protocol.summary(&sum, &file_p) }) catch {};
                if (w.pre_ms != file_p.pre_ms or w.post_ms != file_p.post_ms) w_text.print(", {d} ms before, {d} after", .{ file_p.pre_ms, file_p.post_ms }) catch {};
            } else w_text.print("to {s}", .{entry.file()}) catch {};
            ui.text(w_text.buffered(), theme.text_dim);
            if (self.fileChangedUnderEdits()) {
                ui.newline();
                ui.text("The file changed on disk: your values are kept. revert takes the file's.", theme.text_warn);
            }
        } else {
            ui.text(std.fmt.bufPrint(&text, "as {s} has them ({d} of {d})", .{ entry.file(), self.chosen + 1, self.library.n }) catch "", theme.text_dim);
        }
        if (running and open) ui.text("(not while it plays)", theme.text_dim);
        ui.newline();
        if (!open) return;
        if (w.kind == .segments) return self.drawSegments(ui, &w);
        const fields = [_]struct { f: protocol.Field, label: []const u8, unit: []const u8 }{
            .{ .f = .first_mv, .label = "first", .unit = " mV" },
            .{ .f = .step_mv, .label = "step", .unit = " mV" },
            .{ .f = .count, .label = "count", .unit = "" },
            .{ .f = .step_ms, .label = "duration", .unit = " ms" },
            .{ .f = .interval_ms, .label = "every", .unit = " ms" },
            .{ .f = .pre_ms, .label = "before", .unit = " ms" },
            .{ .f = .post_ms, .label = "after", .unit = " ms" },
        };
        const btn = @round(batch.font.width("-")) + 18;
        const value_w: f32 = @round(batch.font.width("+1000 mV")) + 4;
        const label_w = @round(batch.font.width("duration")) + 8;
        ui.indent = 0;
        for (fields) |fd| {
            if (!self.prepost_shown and (fd.f == .pre_ms or fd.f == .post_ms)) continue;
            const k = @backingInt(fd.f);
            const v = protocol.fieldValue(&w, fd.f);
            const of_file = protocol.fieldValue(&file_p, fd.f);
            const changed = v != of_file;
            const mv = fd.f == .first_mv or fd.f == .step_mv;
            ui.fit(label_w + 2 * btn + 6 + value_w + 6);
            const row_x = ui.x;
            ui.text(fd.label, theme.text_dim);
            ui.x = row_x + label_w;
            self.field_boxes[k][0] = .{ ui.x, ui.y, btn, line_h + 8 };
            var by: i32 = 0;
            if (running) ui.buttonOff("-") else if (ui.button("-", false)) {
                by = -1;
            }
            self.value_boxes[k] = .{ ui.x, ui.y, value_w, line_h + 8 };
            const typing = self.typing != null and self.typing.? == fd.f and !running;
            if (typing) {
                // The number as typed so far, in a box.
                ui.fill(ui.x, ui.y, value_w, line_h + 8, theme.button_on);
                ui.value_colour = theme.text_bright;
                ui.value(std.fmt.bufPrint(&text, "{s}_", .{self.typed_buf[0..self.typed_len]}) catch "", value_w);
            } else {
                if (!running and ui.clicked and inBox(self.value_boxes[k], .{ ui.mouse_x, ui.mouse_y })) self.startTyping(fd.f);
                ui.value_colour = if (running) theme.text_dim else if (changed) theme.text_warn else null;
                ui.value(std.fmt.bufPrint(&text, "{s}{d}{s}", .{ if (mv) plus(v) else "", v, fd.unit }) catch "", value_w);
            }
            ui.value_colour = null;
            self.field_boxes[k][1] = .{ ui.x, ui.y, btn, line_h + 8 };
            if (running) ui.buttonOff("+") else if (ui.button("+", false)) {
                by = 1;
            }
            if (by == 0 and !running and ui.wheel != 0 and inBox(.{ row_x, ui.y, ui.x - row_x, line_h + 8 }, .{ ui.mouse_x, ui.mouse_y })) by = if (ui.wheel < 0) 1 else -1;
            ui.x += 8;
            if (by != 0) self.stepField(fd.f, by, self.shift_held);
            if (fd.f == .first_mv) if (self.holdingNow()) |h| {
                // The levels are the command, from the holding: what they come to at the
                // cell with the amplifier's holding as it is now. (Without it, nothing
                // more is said here: the levels are from the holding, as ever.)
                const last = w.first_mv + @as(f64, @floatFromInt(w.count -| 1)) * w.step_mv;
                var a: [48]u8 = undefined;
                var b: [48]u8 = undefined;
                ui.text(std.fmt.bufPrint(&text, "at the cell {s} to {s} (holding {d} mV)", .{ levelText(&a, w.first_mv, h), levelText(&b, last, h), h }) catch "", theme.text_dim);
                ui.newline();
            };
            if (fd.f == .interval_ms) {
                // The interval is from one step's start to the next one's: what that
                // leaves between steps is said beside it.
                ui.text("(start to start)", theme.text_dim);
                const gap = w.interval_ms - w.step_ms;
                ui.text(std.fmt.bufPrint(&text, "{d} ms between steps", .{gap}) catch "", if (gap < protocol.window_ms) theme.text_warn else theme.text_bright);
                ui.newline();
            }
        }
        if (ui.x > ui.left) ui.newline();
    }

    /// A segments protocol's values, as its file has them (not changed here): the
    /// holding it is written for against the amplifier's, the order, and each segment's
    /// level and duration, those that change from sweep to sweep bright.
    fn drawSegments(self: *Patch, ui: *ui_mod.Ui, w: *const protocol.Protocol) void {
        var text: [240]u8 = undefined;
        var tw: std.Io.Writer = .fixed(&text);
        tw.print("written for a holding of {d} mV", .{w.holding_mv}) catch {};
        const now = self.holdingNow();
        if (now) |h| {
            if (protocol.holdingIsFiles(w, h)) tw.writeAll(": the amplifier's") catch {} else tw.print("; the amplifier holds {d} mV", .{h}) catch {};
        } else tw.writeAll("; the amplifier's is not known") catch {};
        ui.text(tw.buffered(), if (now != null and protocol.holdingIsFiles(w, now.?)) theme.text_dim else theme.text_warn);
        ui.newline();
        tw = .fixed(&text);
        tw.print("{d} sweeps", .{w.count}) catch {};
        if (w.repeats > 1) tw.print(" x {d}", .{w.repeats}) catch {};
        tw.print(", every {d} ms, {s}", .{ w.interval_ms, if (w.order == .shuffled) "shuffled" else "in order" }) catch {};
        if (w.order == .shuffled) if (w.seed) |sd| tw.print(" (seed {d})", .{sd}) catch {};
        ui.text(tw.buffered(), theme.text_dim);
        ui.newline();
        for (w.segs(), 0..) |*sg, i| {
            tw = .fixed(&text);
            var lb: [48]u8 = undefined;
            tw.print("{d}  {s}  ", .{ i + 1, if (sg.name().len > 0) sg.name() else protocol.segmentLabel(&lb, w, i) }) catch {};
            const varies = (!sg.hold and !sg.level.constant(w, w.count)) or !sg.duration.constant(w, w.count);
            if (sg.hold) tw.writeAll("at the holding") catch {} else writeRange(&tw, w, sg.level, " mV");
            tw.writeAll(", ") catch {};
            writeRange(&tw, w, sg.duration, " ms");
            ui.text(tw.buffered(), if (varies) theme.text_bright else theme.text_dim);
            ui.newline();
        }
    }

    /// The steady current of every sweep measured against its step, the line fitted
    /// through them, and that line's slope as a resistance. Returns the y under it.
    fn drawIv(self: *Patch, batch: *font.Batch, fam: *const protocol.Family, x0: f32, y0: f32, w: f32, line_h: f32) f32 {
        var buf: [160]u8 = undefined;
        const shown = self.shownSweep();
        const fit = fam.fit();
        var y = y0;
        if (!fam.iv) {
            // No segment's level changes: steady currents against one level are no I-V.
            _ = batch.label(x0, y + 4, "no I-V: no segment's level changes from sweep to sweep", theme.text_dim);
            return y + line_h + 10;
        }
        if (fit) |f| {
            var ohm_buf: [40]u8 = undefined;
            const slope = if (f.mohm) |m| fmtOhms(&ohm_buf, m) else "not a resistance";
            const end = batch.label(x0, y + 4, std.fmt.bufPrint(&buf, "slope of the family  {s}", .{slope}) catch "", theme.text_bright) + 8;
            _ = batch.label(end, y + 4, std.fmt.bufPrint(&buf, "({d} sweeps, {d:.3} pA/mV)", .{ f.n, f.slope_ns }) catch "", theme.text_dim);
        } else _ = batch.label(x0, y + 4, "slope of the family  \u{2014}", theme.text_dim);
        y += line_h + 10;
        // The plot: steps across, steady currents up, both from 0.
        const h: f32 = 5 * line_h;
        const mv: [2]f64 = .{ @min(0, fam.level_range[0]), @max(0, fam.level_range[1]) };
        var pa: [2]f64 = .{ 0, 0 };
        for (fam.sweeps) |sw| {
            if (sw.measured) pa = .{ @min(pa[0], sw.steady_pa), @max(pa[1], sw.steady_pa) };
        }
        const mv_span = @max(mv[1] - mv[0], 0.1) * 1.1;
        const mv_mid = (mv[0] + mv[1]) / 2;
        const px = struct {
            fn of(x: f32, width: f32, v: f64, mid: f64, span: f64) f32 {
                return x + width / 2 + @as(f32, @floatCast((v - mid) / span)) * width;
            }
        }.of;
        const view: View = .{ .x = x0, .w = w, .top = y + 4, .bottom = y + h - 4, .centre = (pa[0] + pa[1]) / 2, .half = @max((pa[1] - pa[0]) / 2, 0.5) * 1.15 };
        batch.rect(x0, y, w, h, theme.tint_pulse);
        batch.rect(x0, @round(view.y(0)), w, 1, theme.rule);
        batch.rect(@round(px(x0, w, 0, mv_mid, mv_span)), y, 1, h, theme.rule);
        if (fit) |f| {
            // The fitted line, as much of it as is inside the plot.
            var a = mv_mid - mv_span / 2;
            var b = mv_mid + mv_span / 2;
            const pa_lo = view.centre - view.half;
            const pa_hi = view.centre + view.half;
            if (@abs(f.slope_ns) > 1e-9) {
                const at_lo = (pa_lo - f.offset_pa) / f.slope_ns;
                const at_hi = (pa_hi - f.offset_pa) / f.slope_ns;
                a = @max(a, @min(at_lo, at_hi));
                b = @min(b, @max(at_lo, at_hi));
            }
            if (a < b) batch.line(px(x0, w, a, mv_mid, mv_span), view.y(f.offset_pa + f.slope_ns * a), px(x0, w, b, mv_mid, mv_span), view.y(f.offset_pa + f.slope_ns * b), 1, theme.text_dim);
        }
        const colour = traceColour(0);
        for (fam.sweeps, 0..) |sw, k| {
            if (!sw.measured) continue;
            const at: [2]f32 = .{ @round(px(x0, w, sw.step_mv, mv_mid, mv_span)), @round(view.y(sw.steady_pa)) };
            const bright = shown != null and shown.? == k;
            const half: f32 = if (bright) 4 else 2;
            batch.rect(at[0] - half, at[1] - half, 2 * half, 2 * half, if (bright) theme.text_bright else colour);
        }
        y += h + 2;
        // The ends of the steps: as potentials at the cell where the holding is known
        // ("V"), else as the command ("cmd").
        const hold_mv = self.familyHoldingMv();
        var lv: [48]u8 = undefined;
        _ = batch.label(x0, y, std.fmt.bufPrint(&buf, "{s} {s}", .{ if (hold_mv != null) "V" else "cmd", levelText(&lv, mv[0], hold_mv) }) catch "", theme.text_dim);
        const right_text = levelText(&lv, mv[1], hold_mv);
        _ = batch.label(x0 + w - batch.font.width(right_text), y, right_text, theme.text_dim);
        const mid_text = std.fmt.bufPrint(&buf, "steady current, {d:.1} to {d:.1} pA", .{ unsigned0(pa[0], 0.05), unsigned0(pa[1], 0.05) }) catch "";
        _ = batch.label(x0 + (w - batch.font.width(mid_text)) / 2, y, mid_text, theme.text_dim);
        return y + line_h;
    }

    fn drawStrip(self: *Patch, batch: *font.Batch, r: Box, line_h: f32, notes: *const notes_mod.Notes, newest: i64) void {
        const span = history_s * self.o.sample_rate;
        const top = r[1] + line_h + 10;
        const bottom = r[1] + r[3] - 8;
        var buf: [96]u8 = undefined;
        // A line and a label at each decade.
        for ([_][]const u8{ "1 M\u{3A9}", "10 M\u{3A9}", "100 M\u{3A9}", "1 G\u{3A9}", "10 G\u{3A9}" }, 0..) |name, decade| {
            const y = @round(stripY(top, bottom, @floatFromInt(decade)));
            dashed(batch, r[0], r[2], y, theme.rule);
            _ = batch.label(r[0] + 10, y - line_h - 1, name, theme.text_dim);
        }
        // The notes of the last 90 s, as a panel draws them.
        var k: usize = 0;
        while (notes.recentNote(k)) |note| : (k += 1) {
            const age: f64 = @floatFromInt(newest - note.sample);
            if (age < 0 or age > span) continue;
            const x = @round(r[0] + r[2] * @as(f32, @floatCast(1 - age / span)));
            batch.rect(x, r[1], 1, r[3], theme.note_line);
            if (x + 60 < r[0] + r[2]) _ = batch.label(x + 5, r[1] + line_h + 12, notes_mod.prefix(note.text(), 40), theme.note_text);
        }
        // The points, joined where both ends were measured.
        const colour = traceColour(2);
        var prev: ?[2]f32 = null;
        var last: ?struct { at: [2]f32, mohm: f32 } = null;
        for (0..self.history_len) |i| {
            const p = self.history[(self.history_head + i) % self.history.len];
            const age: f64 = @floatFromInt(newest - p.sample);
            if (age > span or std.math.isNan(p.mohm) or p.mohm <= 0) {
                prev = null;
                continue;
            }
            const at: [2]f32 = .{
                r[0] + r[2] * @as(f32, @floatCast(1 - @max(age, 0) / span)),
                stripY(top, bottom, @log10(p.mohm)),
            };
            if (prev) |q| batch.line(q[0], q[1], at[0], at[1], 1.5, colour) else batch.rect(@round(at[0]) - 1, @round(at[1]) - 1, 2, 2, colour);
            prev = at;
            last = .{ .at = at, .mohm = p.mohm };
        }
        if (last) |l| {
            if (prev != null) {
                batch.rect(@round(l.at[0]) - 3, @round(l.at[1]) - 3, 6, 6, colour);
                const text = fmtOhms(&buf, l.mohm);
                _ = batch.label(@min(l.at[0] + 8, r[0] + r[2]) - batch.font.width(text) - 20, l.at[1] - line_h - 6, text, colour);
            }
        }
        var x = batch.label(r[0] + 10, r[1] + 5, "Resistance", theme.text_bright) + 8;
        x = batch.label(x, r[1] + 5, "last 90 s   log scale", theme.text_dim) + 8;
        const every = @as(f64, @floatFromInt(self.o.average * self.period)) / self.o.sample_rate;
        _ = batch.label(x, r[1] + 5, std.fmt.bufPrint(&buf, "one point per {d:.2} s ({d} pulses)", .{ every, self.o.average }) catch "", theme.text_dim);
    }

    /// The Cell section, from (x0, y0) to the display's right edge `right`.
    /// The column, with as much of it as the window has room for: laid out without the
    /// pointer until nothing of it is under the window's edge (`Part`), then drawn.
    fn drawCell(self: *Patch, batch: *font.Batch, x0: f32, y0: f32, right: f32, line_h: f32, notes: *const notes_mod.Notes) void {
        const first = batch.len;
        self.auto_level = 0;
        while (true) {
            self.drawCellPass(batch, x0, y0, right, line_h, notes, false);
            batch.len = first;
            if (self.column_end <= self.frame_h - 2 or self.auto_level == auto_levels) break;
            self.auto_level += 1;
        }
        self.drawCellPass(batch, x0, y0, right, line_h, notes, true);
    }

    /// `live`: the pointer's press and wheel act; else the column is only laid out.
    fn drawCellPass(self: *Patch, batch: *font.Batch, x0: f32, y0: f32, right: f32, line_h: f32, notes: *const notes_mod.Notes, live: bool) void {
        var ui: ui_mod.Ui = .{
            .batch = batch,
            .mouse_x = self.mouse[0],
            .mouse_y = self.mouse[1],
            .clicked = self.click and live,
            .wheel = if (live) self.wheel else 0,
            .left = x0 + 12,
            .x = x0 + 12,
            .y = y0 + 12,
            .width = right,
        };
        // What this frame draws of a pending value (`drawPendingLine`).
        if (live) self.amp_pending_drawn = null;
        // The stop button is drawn later, over this: a press on it is its own.
        if (live and self.stopPressed()) {
            ui.clicked = false;
            self.stopAll();
        }
        defer self.column_end = ui.y + (if (ui.x > ui.left) line_h + 12 else 0);
        // The heading folds the Cell's numbers and the pulse's controls away (p and the
        // keypad's keys go on working); the stages stay beside it.
        self.cell_shown = self.foldShown(self.cell_fold, .cell);
        self.cell_heading_box = .{ ui.x, ui.y, @round(batch.font.width("\u{25BE} Cell")) + 18, line_h + 8 };
        if (ui.heading("Cell", self.cell_shown)) self.cell_fold = if (self.cell_shown) .closed else .open;
        const stages = [_]struct { stage: Stage, label: []const u8 }{
            .{ .stage = .bath, .label = "bath" },
            .{ .stage = .seal, .label = "seal" },
            .{ .stage = .whole_cell, .label = "whole cell" },
        };
        var pressed: ?Stage = null;
        for (stages, &self.stage_boxes) |s, *box| {
            box.* = .{ ui.x, ui.y, @round(batch.font.width(s.label)) + 18, line_h + 8 };
            if (ui.button(s.label, self.stage == s.stage)) pressed = s.stage;
        }
        if (pressed) |s| self.setStage(s);
        ui.newline();
        if (!self.cell_shown) {
            self.off_box = @splat(0);
            self.on_box = @splat(0);
            var line: [96]u8 = undefined;
            ui.text(if (self.killed)
                "Stopped (F12). On or Run starts sampling again: a gap."
            else if (self.on)
                std.fmt.bufPrint(&line, "test pulse on, {s}{d} mV, {d} ms   p", .{ plus(self.amplitude_mv), self.amplitude_mv, self.duration_ms }) catch ""
            else
                "test pulse off: DAC 0 is at 0 V", if (self.on) theme.text_dim else theme.text_warn);
            ui.newline();
            // Why it is off though it was asked for: said folded too.
            if (self.pulse_note_len > 0 and !self.on) {
                ui.text(if (self.autoShown(.long_warnings)) self.pulse_note_buf[0..self.pulse_note_len] else "pulse not switched on: see the log", theme.text_warn);
                ui.newline();
            }
            self.drawAmplifier(&ui, batch, x0, right, line_h);
            self.drawStim(&ui, batch, x0, right, line_h, live);
            self.drawProtocol(&ui, batch, x0, right, line_h);
            self.drawColumnNotes(&ui, batch, x0, right, line_h, notes);
            return;
        }

        // The numbers of this stage, large. A dash where there is none.
        const r = self.result;
        var bufs: [3][24]u8 = undefined;
        const col_w = @floor((right - x0 - 24) / 3);
        var y = ui.y + 4;
        const x = x0 + 12;
        switch (self.stage) {
            .bath, .seal => {
                const value: Value = if (measured(r)) |m| ohms(&bufs[0], m.resistance_mohm) else .none;
                y = readout(batch, x, y, if (self.stage == .bath) "pipette resistance" else "seal resistance", value, true);
            },
            .whole_cell => {
                const fit = fitted(r);
                const yb = readout(batch, x, y, "Ra  access", if (fit) |m| ohms(&bufs[0], m.access_mohm) else .none, true);
                _ = readout(batch, x + col_w, y, "Rm  membrane", if (fit) |m| ohms(&bufs[1], m.resistance_mohm - m.access_mohm) else .none, true);
                _ = readout(batch, x + 2 * col_w, y, "Cm  capacitance", if (fit) |m| .init(std.fmt.bufPrint(&bufs[2], "{d:.1}", .{m.capacitance_pf}) catch "", "pF") else .none, true);
                y = yb;
            },
        }
        // Smaller: what holds at every stage.
        y += 6;
        // The holding current as the band over the panels shows it, the same figure
        // (with the pulse off too: the mean at rest).
        const hold: Value = if (self.hold_text_len > 0) .init(self.hold_text_buf[0..self.hold_text_len], "pA") else .none;
        const noise: Value = if (measured(r)) |m| .init(std.fmt.bufPrint(&bufs[1], "{d:.2}", .{m.noise_pa}) catch "", "pA") else .none;
        const yb = readout(batch, x, y, "holding current", hold, false);
        _ = readout(batch, x + col_w, y, "noise, rms", noise, false);
        switch (self.stage) {
            .bath => {},
            .seal => if (self.pipette_mohm) |p| {
                _ = readout(batch, x + 2 * col_w, y, "pipette in bath", ohms(&bufs[2], p), false);
            },
            .whole_cell => _ = readout(batch, x + 2 * col_w, y, "total resistance", if (measured(r)) |m| ohms(&bufs[2], m.resistance_mohm) else .none, false),
        }
        y = yb + 10;
        batch.rect(x0 + 12, y, right - x0 - 24, 1, theme.rule);

        // The test pulse.
        ui.y = y + 10;
        ui.x = ui.left;
        ui.text("test pulse", theme.text_dim);
        self.off_box = .{ ui.x, ui.y, @round(batch.font.width("off")) + 18, line_h + 8 };
        if (ui.button("off", !self.on)) self.setOn(false);
        self.on_box = .{ ui.x, ui.y, @round(batch.font.width("on")) + 18, line_h + 8 };
        if (ui.button("on", self.on)) self.setOn(true);
        ui.space(10);
        var text: [96]u8 = undefined;
        const amp_step = ui.stepper("", std.fmt.bufPrint(&text, "{s}{d} mV", .{ plus(self.amplitude_mv), self.amplitude_mv }) catch "", 52);
        if (amp_step != 0) self.stepAmplitude(amp_step);
        const dur_step = ui.stepper("", std.fmt.bufPrint(&text, "{d} ms", .{self.duration_ms}) catch "", 52);
        if (dur_step != 0) self.stepDuration(dur_step);
        ui.newline();
        // How many pulses are drawn under their mean: of the display only.
        const over = self.overlayCount();
        const over_step = ui.stepper("overlay", if (over == 0) "mean only" else std.fmt.bufPrint(&text, "{d} pulse{s}", .{ over, if (over == 1) "" else "s" }) catch "", 76);
        if (over_step != 0) self.stepOverlay(over_step);
        if (self.overlay == null) ui.text("by the step's duration", theme.text_dim);
        ui.newline();
        if (self.on) {
            ui.text(std.fmt.bufPrint(&text, "{s}{d:.0} mV on DAC 0; limit \u{B1}{d} mV (\u{B1}{d} mV at the cell)", .{
                plus(self.amplitude_mv), self.amplitude_mv / self.o.command_mv_per_v * 1000, self.o.dac_limit_mv, self.maxAmplitude(),
            }) catch "", theme.text_dim);
        } else ui.text("off: DAC 0 is at 0 V", theme.text_warn);
        if (self.pulse_note_len > 0 and !self.on) {
            ui.newline();
            ui.text(self.pulse_note_buf[0..self.pulse_note_len], theme.text_warn);
        }
        ui.newline();
        if (self.killed) {
            ui.text("Stopped (F12). On or Run starts sampling again: a gap.", theme.text_warn);
            ui.newline();
        }
        self.drawAmplifier(&ui, batch, x0, right, line_h);
        self.drawStim(&ui, batch, x0, right, line_h, live);
        self.drawProtocol(&ui, batch, x0, right, line_h);
        self.drawColumnNotes(&ui, batch, x0, right, line_h, notes);
    }

    /// The Amplifier section: its heading and one line that says how things stand (the
    /// settings in short, "no amplifier", or since when it does not answer), the lines
    /// where the config's scales are not the amplifier's, and, open, every setting read
    /// and the meters. Nothing in it but the heading takes a press.
    fn drawAmplifier(self: *Patch, ui: *ui_mod.Ui, batch: *font.Batch, x0: f32, right: f32, line_h: f32) void {
        var text: [400]u8 = undefined;
        const a = &self.amp;
        const before_rule = batch.len;
        batch.rect(x0 + 12, ui.y, right - x0 - 24, 1, theme.rule);
        ui.y += 10;
        ui.x = ui.left;
        ui.indent = 0;
        // There is something to open once its settings have been read (also while it
        // does not answer: they are shown as they were).
        const can_open = a.has_state and (a.link == .answering or a.link == .lost);
        if (!can_open) {
            // Nothing to open: one plain line, as low as a line can be.
            self.amp_shown = false;
            self.amp_heading_box = @splat(0);
            // With no amplifier the line says nothing that is needed: it goes before
            // anything of the Protocol does. Not answering, it stays.
            if (a.link != .lost and !self.autoShown(.amp_line)) {
                ui.y -= 10;
                batch.len = before_rule;
                return;
            }
            ui.y -= 6;
            _ = ui.textAt(ui.left, ui.y, "Amplifier", theme.text_dim);
            var none: [200]u8 = undefined;
            _ = ui.textAt(ui.left + @round(batch.font.width("Amplifier")) + 14, ui.y, a.statusLine(&none, .screen), if (a.link == .lost) theme.text_warn else theme.text_dim);
            ui.y += line_h + 4;
            ui.x = ui.left;
            return;
        }
        // Left to fold itself while in use (`ampKept`), it gives way as one opened by
        // hand does, last of all, and what cannot be set gives way first.
        const kept = self.amp_fold == .auto and self.ampKept();
        self.amp_shown = can_open and switch (self.amp_fold) {
            .auto => self.autoShown(if (kept) .amp_open else .amp),
            .open => self.autoShown(.amp_open),
            .closed => false,
        };
        const no_room = can_open and self.amp_fold != .closed and (self.amp_fold == .open or kept) and !self.amp_shown;
        self.amp_heading_box = .{ ui.x, ui.y, @round(batch.font.width("\u{25BE} Amplifier")) + 18, line_h + 8 };
        if (ui.heading("Amplifier", self.amp_shown) and can_open) self.amp_fold = if (self.amp_shown) .closed else .open;
        ui.indent = self.amp_heading_box[2] + 6;
        // Open in a window too low for all of it: what can be set here only, and the
        // summary (which those rows show) gives its line to saying so.
        const compact = self.amp_shown and !self.autoShown(if (kept) .amp else .amp_details);
        if (compact and a.link == .answering) ui.text("the rest folded: no room", theme.text_dim) else textByParts(ui, a.statusLine(&text, .screen), switch (a.link) {
            .off, .absent => theme.text_dim,
            .lost => theme.text_warn,
            .answering => theme.text_bright,
        });
        ui.newline();
        ui.indent = 0;
        // Folded (by hand, or for want of room) with a value pending or being typed: it
        // is said here, in a line of its own, with Apply. A pending change is always on
        // the screen before it can be sent.
        if (!self.amp_shown) self.drawPendingFolded(ui, line_h);
        // The config against the amplifier: said whether the section is open or not.
        if (no_room and self.amp_pending == null and !self.amp_typing) {
            ui.text("no room for its settings in a window this low", theme.text_dim);
            ui.newline();
        }
        if (self.scales_stale) {
            ui.text(std.fmt.bufPrint(&text, "scales kept as it last said: {d} pA/V, {d} mV/V", .{ @round(self.o.pa_per_count / @max(self.o.adc_v_per_bit, 1e-30) * 1000) / 1000, self.o.command_mv_per_v }) catch "", theme.text_warn);
            ui.newline();
        }
        if (self.amp_message_len > 0) {
            ui.text(self.amp_message_buf[0..self.amp_message_len], if (self.amp_message_bad) theme.text_warn else theme.text_bright);
            ui.newline();
        }
        // What dimna uses against what the amplifier is set to: where it follows the
        // amplifier they are the same, and nothing is said.
        var warn_bufs: [2][320]u8 = undefined;
        // (Followed: the amplifier's own, from this turn or the next.)
        var in_force = self.amp_expect;
        if (in_force.primary) |*pr| if (pr.units == .pA and self.scales_from_amp[0]) if (a.state.primaryScale()) |k| if (k.units == .pA) {
            pr.per_volt = k.per_volt;
        };
        if (in_force.command_mv_per_v != null and self.scales_from_amp[1]) if (a.state.commandScale()) |k| if (k.units == .mV) {
            in_force.command_mv_per_v = k.per_volt;
        };
        const warnings = in_force.warnings(a, &warn_bufs);
        if (self.autoShown(.long_warnings)) {
            for (warnings) |line| if (line) |l| {
                ui.text(l, theme.text_warn);
                ui.newline();
            };
        } else if (warnings[0] != null) {
            // No room for them in full (a low window): that they differ, in one line.
            ui.text("config, amplifier scales differ: see log", theme.text_warn);
            ui.newline();
        }
        if (!self.amp_shown) return;

        const s = &a.state;
        const dot = " \u{B7} ";
        var v: [5][64]u8 = undefined;
        const label_w = @round(batch.font.width("secondary")) + 14;
        const colour = if (a.link == .answering) theme.text_bright else theme.text_dim;
        const Row = struct {
            ui: *ui_mod.Ui,
            label_w: f32,
            line_h: f32,
            colour: Colour,
            fn put(r: @This(), label: []const u8, value: []const u8) void {
                r.ui.x = r.ui.left;
                _ = r.ui.textAt(r.ui.x, r.ui.y + 4, label, theme.text_dim);
                r.ui.x = r.ui.left + r.label_w;
                r.ui.indent = r.label_w;
                r.ui.text(value, r.colour);
                r.ui.x = r.ui.left;
                r.ui.y += r.line_h + 6;
            }
        };
        const row: Row = .{ .ui = ui, .label_w = label_w, .line_h = line_h, .colour = colour };
        const val = struct {
            fn f(buf: *[64]u8, st: *const mc.State, field: mc.Field) []const u8 {
                return mc.valueText(buf, st, field, .screen);
            }
        }.f;
        if (a.link == .lost) row.put("", "as last read:");
        if (!compact or a.link != .answering or a.state.mode != .vc) row.put("mode", std.fmt.bufPrint(&text, "{s}   {s}{s}Rf {s}", .{ s.mode.name(), s.mode.words(), dot, val(&v[0], s, .feedback_resistor) }) catch "");
        // The four that can be set here, each with its steps; a value that is pending
        // is shown in its place, and under it what it was, with Apply and discard.
        const settable = [_]struct { which: AmpField, label: []const u8, field: mc.Field }{
            .{ .which = .holding, .label = "holding", .field = .holding },
            .{ .which = .gain, .label = "gain", .field = .primary_gain },
            .{ .which = .filter, .label = "filter", .field = .primary_filter },
            .{ .which = .command, .label = "command", .field = .command_sensitivity },
        };
        const can_set = a.link == .answering and s.mode == .vc and self.amp_gate != null;
        const value_w = @round(batch.font.width("-200.00 mV_")) + 8;
        const btn = @round(batch.font.width("+")) + 18;
        self.amp_boxes = @splat(@splat(@splat(0)));
        self.amp_value_box = @splat(0);
        self.amp_apply_box = @splat(0);
        self.amp_discard_box = @splat(0);
        for (settable, 0..) |st, k| {
            if (!can_set) {
                // Shown only: current clamp, or the amplifier is not answering.
                row.put(st.label, switch (st.which) {
                    .filter => std.fmt.bufPrint(&text, "{s} {s}{s}{s}", .{ val(&v[0], s, .primary_filter_type), val(&v[1], s, .primary_filter), dot, val(&v[2], s, .primary_ac_coupling) }) catch "",
                    else => val(&v[0], s, st.field),
                });
                continue;
            }
            const pending: ?mc.Setting = if (self.amp_pending) |p| (if (ampFieldOf(p) == st.which) p else null) else null;
            ui.x = ui.left;
            _ = ui.textAt(ui.x, ui.y + 4, st.label, theme.text_dim);
            ui.x = ui.left + label_w;
            self.amp_boxes[k][0] = .{ ui.x, ui.y, btn, line_h + 8 };
            var by: i32 = 0;
            if (ui.button("-", false)) by = -1;
            const typing = st.which == .holding and self.amp_typing;
            if (st.which == .holding) self.amp_value_box = .{ ui.x, ui.y, value_w, line_h + 8 };
            const shown: []const u8 = if (pending) |p| pendingText(&v[0], s, p) else val(&v[0], s, st.field);
            if (typing) {
                ui.fill(ui.x, ui.y, value_w, line_h + 8, theme.button_on);
                ui.value_colour = theme.text_bright;
                ui.value(std.fmt.bufPrint(&v[1], "{s}_", .{self.amp_typed_buf[0..self.amp_typed_len]}) catch "", value_w);
            } else {
                if (st.which == .holding and ui.clicked and inBox(self.amp_value_box, .{ ui.mouse_x, ui.mouse_y })) self.ampStartTyping();
                ui.value_colour = if (pending != null) theme.text_warn else null;
                ui.value(shown, value_w);
            }
            ui.value_colour = null;
            self.amp_boxes[k][1] = .{ ui.x, ui.y, btn, line_h + 8 };
            if (ui.button("+", false)) by = 1;
            if (by != 0) self.ampStep(st.which, by, self.shift_held);
            ui.x += 8;
            // Beside it, what there is room for: in full, short, or nothing.
            const room = ui.width - 8 - ui.x;
            const side: [2][]const u8, const side_colour = switch (st.which) {
                .holding => .{ .{ "with pipette offset", "+ offset" }, theme.text_dim },
                .gain => blk: {
                    var w: std.Io.Writer = .fixed(&text);
                    w.print("{s}", .{val(&v[1], s, .primary_signal)}) catch {};
                    const at = w.buffered().len;
                    if (s.primaryScale()) |sc| w.print("{s}{d} {t}/V", .{ dot, @round(sc.per_volt * 1000) / 1000, sc.units }) catch {};
                    break :blk .{ .{ w.buffered(), if (w.buffered().len > at) w.buffered()[at + dot.len ..] else "" }, colour };
                },
                .filter => .{ .{ std.fmt.bufPrint(&v[3], "{s}{s}{s}", .{ val(&v[1], s, .primary_filter_type), dot, val(&v[2], s, .primary_ac_coupling) }) catch "", val(&v[4], s, .primary_filter_type) }, colour },
                .command => .{ .{ "", "" }, colour },
            };
            for (side) |t| if (t.len > 0 and batch.font.width(t) <= room) {
                _ = ui.textAt(ui.x, ui.y + 4, t, side_colour);
                break;
            };
            ui.x = ui.left;
            ui.y += line_h + 10;
            if (pending) |p| {
                ui.x = ui.left + label_w;
                const line = std.fmt.bufPrint(&text, "was {s}, will be {s}", .{ val(&v[1], s, st.field), shown }) catch "";
                self.drawPendingLine(ui, line_h, p, line, label_w);
            }
        }
        // In a low window, what cannot be set here gives way before the section folds.
        if (compact) {
            ui.indent = 0;
            ui.y += 4;
            return;
        }
        if (!can_set) {
            var w: std.Io.Writer = .fixed(&text);
            w.print("{s}", .{val(&v[0], s, .primary_signal)}) catch {};
            if (s.primaryScale()) |sc| w.print("{s}{d} {t}/V", .{ dot, @round(sc.per_volt * 1000) / 1000, sc.units }) catch {};
            row.put("primary", w.buffered());
        }
        row.put("secondary", std.fmt.bufPrint(&text, "gain {s}{s}lowpass {s}", .{ val(&v[0], s, .secondary_gain), dot, val(&v[1], s, .secondary_lowpass) }) catch "");
        if (s.mode == .vc) {
            row.put("whole cell", std.fmt.bufPrint(&text, "{s}{s}{s}{s}{s}", .{ val(&v[0], s, .whole_cell), dot, val(&v[1], s, .whole_cell_cm), dot, val(&v[2], s, .whole_cell_rs) }) catch "");
            row.put("Rs comp", std.fmt.bufPrint(&text, "{s}{s}corr {s}{s}pred {s}", .{ val(&v[0], s, .rs_bandwidth), dot, val(&v[1], s, .rs_correction), dot, val(&v[2], s, .rs_prediction) }) catch "");
            row.put("Cp fast", std.fmt.bufPrint(&text, "{s}{s}{s}", .{ val(&v[0], s, .cp_fast), dot, val(&v[1], s, .cp_fast_tau) }) catch "");
            row.put("Cp slow", std.fmt.bufPrint(&text, "{s}{s}{s}{s}", .{ val(&v[0], s, .cp_slow), dot, val(&v[1], s, .cp_slow_tau), if (s.code(.cp_slow_tau_x20) == 1) " x 20" else "" }) catch "");
            row.put("leak sub", std.fmt.bufPrint(&text, "{s}{s}{s}", .{ val(&v[0], s, .leak_subtraction), dot, val(&v[1], s, .leak_resistance) }) catch "");
        } else {
            row.put("bridge", std.fmt.bufPrint(&text, "{s}{s}{s}", .{ val(&v[0], s, .bridge_balance), dot, val(&v[1], s, .bridge_resistance) }) catch "");
            row.put("Cp neut", val(&v[0], s, .cp_neutralization));
            row.put("offset", val(&v[0], s, .ic_pipette_offset));
        }
        row.put("meters", if (a.link == .answering and a.meters.valid)
            std.fmt.bufPrint(&text, "Vm {d:.1} mV     Im {d:.1} pA", .{ unsigned0(a.meters.v_mv, 0.05), unsigned0(a.meters.i_pa, 0.05) }) catch ""
        else
            "\u{2013}");
        const dim: Row = .{ .ui = ui, .label_w = 0, .line_h = line_h, .colour = theme.text_dim };
        dim.put("", std.fmt.bufPrint(&text, "s/n {s}{s}firmware {s}", .{ a.ident.serialNumber(), dot, a.ident.firmwareVersion() }) catch "");
        ui.indent = 0;
        ui.y += 4;
    }

    /// The Amplifier section, left to fold itself, keeps what can be set before the rest
    /// of the column gives way: while a value is pending or typed, and once one was
    /// stepped, typed or set here, until the next Run.
    fn ampKept(self: *const Patch) bool {
        return self.amp_pending != null or self.amp_typing or self.amp_in_use;
    }

    /// The pending value's line, `line` from `ui.x`, with Apply and discard after it
    /// (a row on from `indent` where they do not fit). Noted as drawn
    /// (`amp_pending_drawn`) when the line is inside the window: Enter sends only then.
    fn drawPendingLine(self: *Patch, ui: *ui_mod.Ui, line_h: f32, p: mc.Setting, line: []const u8, indent: f32) void {
        if (ui.y + line_h + 8 <= self.frame_h) self.amp_pending_drawn = p;
        ui.x = ui.textAt(ui.x, ui.y + 4, line, theme.text_warn) + 12;
        ui.indent = indent;
        ui.fit(ui.buttonWidth("Apply   Enter"));
        self.amp_apply_box = .{ ui.x, ui.y, ui.buttonWidth("Apply   Enter"), line_h + 8 };
        if (ui.button("Apply   Enter", true)) self.ampApply();
        ui.fit(ui.buttonWidth("discard   Esc"));
        self.amp_discard_box = .{ ui.x, ui.y, ui.buttonWidth("discard   Esc"), line_h + 8 };
        if (ui.button("discard   Esc", false)) self.ampDiscard();
        ui.indent = 0;
        ui.x = ui.left;
        ui.y += line_h + 10;
    }

    /// With the section folded: the value pending ("holding: was 0 mV, will be -7 mV",
    /// Apply, discard), or the one being typed, in a line under the heading.
    fn drawPendingFolded(self: *Patch, ui: *ui_mod.Ui, line_h: f32) void {
        const s = &self.amp.state;
        if (self.amp.link != .answering or s.mode != .vc) return;
        var text: [200]u8 = undefined;
        if (self.amp_typing) {
            ui.text(std.fmt.bufPrint(&text, "holding: {s}_ mV typed   Enter: pending   Esc: let go", .{self.amp_typed_buf[0..self.amp_typed_len]}) catch "", theme.text_warn);
            ui.newline();
            return;
        }
        const p = self.amp_pending orelse return;
        var was_buf: [64]u8 = undefined;
        var will_buf: [64]u8 = undefined;
        const field = ampMcField(ampFieldOf(p));
        const line = std.fmt.bufPrint(&text, "{t}: was {s}, will be {s}", .{ ampFieldOf(p), mc.valueText(&was_buf, s, field, .screen), pendingText(&will_buf, s, p) }) catch "";
        ui.x = ui.left;
        self.drawPendingLine(ui, line_h, p, line, 0);
    }

    fn ampMcField(which: AmpField) mc.Field {
        return switch (which) {
            .holding => .holding,
            .gain => .primary_gain,
            .filter => .primary_filter,
            .command => .command_sensitivity,
        };
    }

    /// A pending value as the section writes it ("-7 mV", "2", "1 kHz", "100 mV/V").
    fn pendingText(buf: *[64]u8, s: *const mc.State, p: mc.Setting) []const u8 {
        var ps = s.*;
        return switch (p) {
            .holding_mv => |mv| std.fmt.bufPrint(buf, "{d} mV", .{mv}) catch "",
            .primary_gain => |g| std.fmt.bufPrint(buf, "{d}", .{g}) catch "",
            .primary_filter_hz => |hz| blk: {
                ps.codes[@backingInt(mc.Field.primary_filter)] = mc.filterIndex(hz) orelse 0;
                break :blk mc.valueText(buf, &ps, .primary_filter, .screen);
            },
            .command_index => |c| blk: {
                ps.codes[@backingInt(mc.Field.command_sensitivity)] = c;
                break :blk mc.valueText(buf, &ps, .command_sensitivity, .screen);
            },
        };
    }

    /// The Master-8 section: as low in the column's order of giving way as the
    /// Amplifier's, and its change pending never out of the window unseen.
    fn drawStim(self: *Patch, ui: *ui_mod.Ui, batch: *font.Batch, x0: f32, right: f32, line_h: f32, live: bool) void {
        self.stim.draw(ui, batch, x0, right, line_h, .{
            .auto_open = self.autoShown(.amp),
            .open_ok = self.autoShown(.amp_open),
            .line_ok = self.autoShown(.amp_line),
            .long_ok = self.autoShown(.long_warnings),
            .frame_h = self.frame_h,
            .live = live,
            .running = self.protocolRunning(),
        });
    }

    fn drawColumnNotes(self: *Patch, ui: *ui_mod.Ui, batch: *font.Batch, x0: f32, right: f32, line_h: f32, notes: *const notes_mod.Notes) void {

        // The notes, while the second row's Notes is open: a button that opens one to be
        // typed, and what the control window's Notes section holds.
        self.note_open_box = @splat(0);
        if (!self.notes_open) return;
        batch.rect(x0 + 12, ui.y, right - x0 - 24, 1, theme.rule);
        ui.y += 10;
        ui.text(i18n.text(.section_notes), theme.text_dim);
        const open_label = "type a note   /";
        self.note_open_box = .{ ui.x, ui.y, @round(batch.font.width(open_label)) + 18, line_h + 8 };
        if (ui.button(open_label, notes.editing)) self.note_open_ask = true;
        ui.newline();
        const status = session.notesStatus(notes, self.o.sample_rate);
        if (control.notesBody(ui, &status)) |preset| self.preset_ask = preset;
    }
};

/// A number and its unit, or nothing measured.
/// `string` as `ui.text` puts it, but where it does not fit the row it is broken only
/// between its parts (" · " between them), each kept whole: "hold -70 mV" is never
/// split over two rows.
fn textByParts(ui: *ui_mod.Ui, string: []const u8, colour: Colour) void {
    const dot = " \u{B7} ";
    if (ui.x + ui.batch.font.width(string) <= ui.width - 8 or std.mem.indexOf(u8, string, dot) == null) return ui.text(string, colour);
    var buf: [128]u8 = undefined;
    var it = std.mem.splitSequence(u8, string, dot);
    while (it.next()) |part| {
        const piece = if (it.peek() == null) part else std.fmt.bufPrint(&buf, "{s} \u{B7}", .{part}) catch part;
        ui.text(piece, colour);
    }
}

const Value = union(enum) {
    none,
    some: struct { number: []const u8, unit: []const u8 },

    fn init(number: []const u8, unit: []const u8) Value {
        return .{ .some = .{ .number = number, .unit = unit } };
    }
};

/// The measurement, if it found a pulse and a current with it.
fn measured(r: ?testpulse.Result) ?testpulse.Result {
    const m = r orelse return null;
    return if (m.ok) m else null;
}

/// The measurement, if its transient was fitted too.
fn fitted(r: ?testpulse.Result) ?testpulse.Result {
    const m = measured(r) orelse return null;
    return if (m.fit_ok) m else null;
}

/// A label, and under it the number (large or not) with its unit; a dash for none.
/// Returns the y under it.
fn readout(batch: *font.Batch, x: f32, y: f32, label: []const u8, value: Value, large: bool) f32 {
    const f = batch.font;
    const line_h = @round(f.line_height);
    _ = batch.text(x, y, label, theme.text_dim);
    const ny = y + line_h + 2;
    switch (value) {
        .none => {
            // The dash sits where a number's middle would be.
            const h = if (large) @round(f.bigLineHeight()) else line_h;
            _ = batch.text(x, ny + (h - line_h) / 2, "\u{2013}", theme.text_dim);
            return ny + h;
        },
        .some => |v| {
            if (!large) {
                const after = batch.text(x, ny, v.number, theme.text_bright);
                _ = batch.text(after + 4, ny, v.unit, theme.text_bright);
                return ny + line_h;
            }
            const after = batch.textBig(x, ny, v.number, theme.text_bright);
            // The unit on the number's baseline.
            const drop = if (f.has_big) @round(f.big_ascent) - @round(f.ascent) else 0;
            _ = batch.text(after + 6, ny + drop, v.unit, theme.text_bright);
            return ny + @round(f.bigLineHeight());
        },
    }
}

/// What the current's panel says it draws: `shown` single pulses and the mean of `kept`.
fn overlayText(buf: []u8, shown: usize, kept: usize) []const u8 {
    if (shown == kept) return std.fmt.bufPrint(buf, "{d} pulses and their mean", .{kept}) catch "";
    if (shown == 0) return std.fmt.bufPrint(buf, "the mean of {d} pulses", .{kept}) catch "";
    return std.fmt.bufPrint(buf, "the newest {d} of {d} pulses, and the mean of the {d}", .{ shown, kept, kept }) catch "";
}

/// "+" before a number that is above 0, so that a step's sign is always written.
/// A level of a family as the sweeps' screen writes it: with the holding known, the
/// potential at the cell ("-74 mV"); without, the command from the holding ("-4 mV").
fn levelText(buf: []u8, command_mv: f64, holding_mv: ?f64) []const u8 {
    const v = if (holding_mv) |h| @round((command_mv + h) * 1000) / 1000 else command_mv;
    return std.fmt.bufPrint(buf, "{s}{d} mV", .{ if (holding_mv == null) plus(v) else "", v }) catch "";
}

/// A segment's value over the family: `-40 mV`, `-110 to -40 mV`, `2 to 1000 ms (log)`,
/// `100, 200, 400 ms (list)` (a long list by its ends).
fn writeRange(w: *std.Io.Writer, p: *const protocol.Protocol, v: protocol.Values, unit: []const u8) void {
    const first = p.valueOf(v, 0);
    const last = p.valueOf(v, p.count -| 1);
    if (v.constant(p, p.count)) {
        w.print("{d}{s}", .{ protocol.roundTo(first, 2), unit }) catch {};
        return;
    }
    switch (v) {
        .list => |l| if (l.len <= 4) {
            for (p.list_values[l.at..][0..l.len], 0..) |x, i| w.print("{s}{d}", .{ if (i > 0) ", " else "", x }) catch {};
            w.print("{s} (list)", .{unit}) catch {};
            return;
        },
        else => {},
    }
    w.print("{d} to {d}{s}{s}", .{ protocol.roundTo(first, 2), protocol.roundTo(last, 2), unit, switch (v) {
        .log => " (log)",
        .list => " (list)",
        .linear => "",
    } }) catch {};
}

fn plus(v: f64) []const u8 {
    return if (v > 0) "+" else "";
}

/// `v`, or 0 when it would print as "-0.0" (nearer 0 than `half_step`).
fn unsigned0(v: f64, half_step: f64) f64 {
    return if (@abs(v) < half_step) 0 else v;
}

/// A resistance as a number and "MΩ" or "GΩ": three figures.
fn ohms(buf: []u8, mohm: f64) Value {
    const g = mohm >= 1000;
    const v = if (g) mohm / 1000 else mohm;
    const number = if (v >= 100)
        std.fmt.bufPrint(buf, "{d:.0}", .{v})
    else if (v >= 10)
        std.fmt.bufPrint(buf, "{d:.1}", .{v})
    else
        std.fmt.bufPrint(buf, "{d:.2}", .{v});
    return .init(number catch "", if (g) "G\u{3A9}" else "M\u{3A9}");
}

fn fmtOhms(buf: []u8, mohm: f64) []const u8 {
    var number: [24]u8 = undefined;
    const v = ohms(&number, mohm).some;
    return std.fmt.bufPrint(buf, "{s} {s}", .{ v.number, v.unit }) catch "";
}

/// For a note (plain ASCII in the recording's files): "4.60 MOhm", "1.04 GOhm".
fn fmtOhmsAscii(buf: []u8, mohm: f64) []const u8 {
    var number: [24]u8 = undefined;
    const v = ohms(&number, mohm).some;
    return std.fmt.bufPrint(buf, "{s} {s}", .{ v.number, if (mohm >= 1000) "GOhm" else "MOhm" }) catch "";
}

/// 1, 2, 5, 10, 20, 50, ...: step `s` of them (0 is 1).
fn stepValue(s: i32) f64 {
    const mantissa = [_]f64{ 1, 2, 5 };
    return mantissa[@intCast(@mod(s, 3))] * std.math.pow(f64, 10, @floatFromInt(@divFloor(s, 3)));
}

fn stripY(top: f32, bottom: f32, log_mohm: f32) f32 {
    const f = (std.math.clamp(log_mohm, log_lo, log_hi) - log_lo) / (log_hi - log_lo);
    return bottom - (bottom - top) * f;
}

fn inBox(b: Box, at: [2]f32) bool {
    return at[0] >= b[0] and at[0] < b[0] + b[2] and at[1] >= b[1] and at[1] < b[1] + b[3];
}

fn colourOf(c: [4]f32) Colour {
    var out: Colour = undefined;
    for (&out, c) |*o, v| o.* = @intFromFloat(std.math.clamp(@round(v * 255), 0, 255));
    return out;
}

/// The display's trace colour `i`, as the batch takes colours.
fn traceColour(i: usize) Colour {
    const c = theme.trace[i & 7];
    return colourOf(.{ c[0], c[1], c[2], 1 });
}

/// A dashed line across: 4 pixels on, 4 off.
fn dashed(batch: *font.Batch, x: f32, w: f32, y: f32, colour: Colour) void {
    var at: f32 = 0;
    while (at < w) : (at += 8) batch.rect(x + at, @round(y), @min(4, w - at), 1, colour);
}

/// Where values are in a panel: `centre` at the middle between `top` and `bottom`, `half`
/// from there to either. What is outside is drawn at the edge it left by.
const View = struct {
    x: f32,
    w: f32,
    top: f32,
    bottom: f32,
    centre: f64,
    half: f64,

    fn y(self: View, value: f64) f32 {
        const mid = (self.top + self.bottom) / 2;
        const at = mid - @as(f32, @floatCast((value - self.centre) / self.half)) * (self.bottom - self.top) / 2;
        // (A panel with no height, in a window lower than its margins: at its top.)
        return std.math.clamp(at, self.top, @max(self.top, self.bottom));
    }

    /// `values` as points `dx` pixels apart, the first at `x_first`, joined by straight
    /// lines; what is left of the panel's left side or right of its right is cut off
    /// (the line to a sample outside ends at the side, where that line crosses it).
    /// `dots`: each sample inside is marked.
    fn points(self: View, batch: *font.Batch, values: []const f32, x_first: f32, dx: f32, thick: f32, colour: Colour, dots: bool) void {
        const left = self.x;
        const right = self.x + self.w;
        var px = x_first;
        var py = self.y(values[0]);
        for (values[1..], 1..) |v, k| {
            const x = x_first + dx * @as(f32, @floatFromInt(k));
            const yv = self.y(v);
            defer {
                px = x;
                py = yv;
            }
            if (x <= left or px >= right) continue;
            if ((py == self.top and yv == self.top) or (py == self.bottom and yv == self.bottom)) continue;
            var x0 = px;
            var y0 = py;
            var x1 = x;
            var y1 = yv;
            if (x0 < left) {
                y0 = py + (yv - py) * (left - px) / (x - px);
                x0 = left;
            }
            if (x1 > right) {
                y1 = py + (yv - py) * (right - px) / (x - px);
                x1 = right;
            }
            batch.line(x0, y0, x1, y1, thick, colour);
        }
        if (!dots) return;
        const size: f32 = if (thick > 1) 5 else 3;
        var solid = colour;
        solid[3] = @max(solid[3], 160);
        for (values, 0..) |v, k| {
            const x = x_first + dx * @as(f32, @floatFromInt(k));
            const yv = self.y(v);
            if (x < left or x > right or yv == self.top or yv == self.bottom) continue;
            batch.rect(@round(x - size / 2), @round(yv - size / 2), size, size, solid);
        }
    }

    /// `values` across the panel's width: joined point to point when there are no more of
    /// them than `most`, else as that many columns from each one's least to its greatest.
    /// A stretch wholly outside is not drawn.
    fn trace(self: View, batch: *font.Batch, values: []const f32, most: usize, thick: f32, colour: Colour) void {
        const n = values.len;
        if (n < 2 or most < 2) return;
        if (n <= most) {
            var px = self.x;
            var py = self.y(values[0]);
            for (values[1..], 1..) |v, k| {
                const x = self.x + self.w * @as(f32, @floatFromInt(k)) / @as(f32, @floatFromInt(n));
                const yv = self.y(v);
                if (!((py == self.top and yv == self.top) or (py == self.bottom and yv == self.bottom))) batch.line(px, py, x, yv, thick, colour);
                px = x;
                py = yv;
            }
            return;
        }
        const col_w = self.w / @as(f32, @floatFromInt(most));
        var prev_y: ?f32 = null;
        for (0..most) |c| {
            const from = c * n / most;
            const to = @max(from + 1, (c + 1) * n / most);
            var lo = values[from];
            var hi = values[from];
            for (values[from..to]) |v| {
                lo = @min(lo, v);
                hi = @max(hi, v);
            }
            var y_top = self.y(hi);
            var y_bottom = self.y(lo);
            // Joined to the column before, so that a slope has no holes.
            if (prev_y) |p| {
                y_top = @min(y_top, p);
                y_bottom = @max(y_bottom, p);
            }
            prev_y = (self.y(hi) + self.y(lo)) / 2;
            if (y_top == y_bottom and (y_top == self.top or y_top == self.bottom)) continue;
            batch.rect(self.x + col_w * @as(f32, @floatFromInt(c)), y_top, @max(1, col_w), @max(thick, y_bottom - y_top), colour);
        }
    }
};

// ---- Tests ----
//
// The patch display drawn into a batch with the display tests' hand-made font (every
// character 8 pixels wide, a 1x1 quad that names it; no large figures, so a read-out's
// number is an ordinary text run), and read back as text: `display.writeQuads`.

const testing = std.testing;
const display_mod = @import("display.zig");
const gaussian = dimna.ced1401_fake.gaussian;

/// What is on the headstage of the rig these tests imitate: a resistor of `rm` megohms, or
/// with `cm` a cell behind `ra`.
pub const Cell = struct { ra: f64 = 0, rm: f64, cm: f64 = 0, noise: f64 = 0 };

/// A patch display with an imitated 1401 feeding it, for the tests here and for the
/// display's (which draw it whole, with what the display puts over it).
pub const TestRig = struct {
    patch: Patch,
    face: font.Font,
    vertices: []font.Vertex,
    notes: notes_mod.Notes = .{},
    cell: Cell = .{ .rm = 5 },
    /// The pulse the imitated 1401 plays: the step in counts (0: none) and its period.
    step: i16 = 1638,
    period: usize = 400,
    /// The next sample to make, and where the pulse's periods count from.
    n: i64 = 0,
    origin: i64 = 0,
    /// Quads in the last frame drawn.
    quads: usize = 0,
    /// The protocol the imitated 1401 plays, as its source would tell of it; what was
    /// asked of it last; and the protocols folder of the test (`useProtocols`).
    run: protocol.Status = .{},
    run_p: protocol.Protocol = .{},
    asked: ?dimna.types.ProtocolCommand = null,
    runs_asked: usize = 0,
    /// The run as it is played: each sweep's segments (`protocol.Plan`).
    plan: ?protocol.Plan = null,
    dir: ?testing.TmpDir = null,
    /// What the imitated amplifier makes of a volt: pA of its primary output, and mV at
    /// the cell of its command input (a gain or a sensitivity changed: `setScales`).
    pa_per_v: f64 = 2000,
    cmd_mv_per_v: f64 = 20,
    /// A current the cell draws at the holding potential, in pA, whatever plays; and
    /// mains hum on it, its amplitude in pA and its frequency.
    rest_pa: f64 = 0,
    hum_pa: f64 = 0,
    hum_hz: f64 = 60,

    const v_per_count = 5.0 / 32768.0;

    pub fn init(self: *TestRig) !void {
        self.* = .{
            .patch = try Patch.init(testing.allocator, .{
                .sample_rate = 20_000,
                .channels = 2,
                .current_index = 0,
                .command_index = 1,
                .pa_per_count = v_per_count * 2000,
                .mv_per_count = v_per_count * 20,
                .adc_v_per_bit = v_per_count,
                .command_mv_per_v = 20,
                .dac_limit_mv = 300,
                .amplitude_mv = 5,
                .period_ms = 20,
                .current_name = "Im1",
                .command_name = "Vcmd1",
                .title = "simulated CED Power1401 20 kHz",
            }),
            .face = display_mod.frameFont(16, false),
            .vertices = try testing.allocator.alloc(font.Vertex, display_mod.max_text_vertices),
        };
        // As after a press of on that the 1401 has taken.
        self.patch.on = true;
    }

    /// The imitated 1401 takes what was asked: the request, if there is one.
    fn take(self: *TestRig) ?dimna.types.PulseCommand {
        const cmd = self.patch.takeRequest() orelse return null;
        if (!cmd.on) self.step = 0 else {
            self.step = @intFromFloat(@round(cmd.amplitude_mv / self.cmd_mv_per_v / v_per_count));
            self.period = @intFromFloat(cmd.period_ms * 20);
        }
        self.patch.applied(self.patch.sent, self.n, self.origin);
        return cmd;
    }

    /// A protocols folder of the test's own, holding `files` (name, text), read by the
    /// display as it reads the real one. The limit and the stretch that plays are those
    /// of the owner's rig (500 mV, 800 ms).
    pub fn useProtocols(self: *TestRig, files: []const [2][]const u8) !void {
        self.dir = testing.tmpDir(.{ .iterate = true });
        for (files) |f| try self.dir.?.dir.writeFile(testing.io, .{ .sub_path = f[0], .data = f[1] });
        const n = try self.dir.?.dir.realPath(testing.io, &self.patch.dir_buf);
        self.patch.dir_len = n;
        self.patch.io = testing.io;
        self.patch.o.dac_limit_mv = 500;
        self.patch.o.region_samples = 16_000;
        self.patch.rescan();
    }

    /// The imitated 1401 takes a protocol's run or stop, if one was asked, as its source
    /// does: the first sweep begins a tenth of a second on.
    pub fn takeProtocol(self: *TestRig) void {
        const cmd = self.patch.takeProtocol() orelse return;
        self.asked = cmd;
        switch (cmd) {
            .run => |req| {
                self.runs_asked += 1;
                self.step = 0;
                self.run_p = req.p;
                var msg: protocol.Message = .{};
                const t = protocol.checkAt(&req.p, .{ .sample_rate = 20_000, .region_samples = 16_000, .dac_limit_mv = self.patch.o.dac_limit_mv, .command_mv_per_v = 20 }, req.holding_mv orelse req.p.holding_mv, &msg).?;
                if (self.plan) |*pl| pl.deinit();
                self.plan = protocol.Plan.init(testing.allocator, &req.p, 20_000, req.holding_mv orelse 0, req.seed) catch null;
                self.run = .{ .run = self.run.run + 1, .state = .running, .start = self.n + 2000, .timing = t, .sweeps = @intCast(req.p.sweeps()) };
            },
            .stop => if (self.run.state == .running) {
                self.run.state = .stopped;
                self.run.reason = .stop;
                self.run.ended = self.n;
            },
        }
        self.patch.protocolStatus(&self.run);
    }

    /// The protocol's level at the cell (mV) that shows in frame `i`, if a step does.
    fn protocolLevel(self: *const TestRig, i: i64) ?f64 {
        if (self.run.run == 0) return null;
        const t = self.run.timing;
        const d = i - 1 - self.run.start;
        if (d < 0) return null;
        if (self.run.state == .stopped and i - 1 >= self.run.ended) return null;
        const k: usize = @intCast(@divFloor(d, @as(i64, @intCast(t.interval))));
        const off: usize = @intCast(@mod(d, @as(i64, @intCast(t.interval))));
        if (k >= self.run.sweeps) return null;
        const plan = &(self.plan orelse return null);
        const seg = plan.segmentAt(k, off) orelse return null;
        const command = plan.command_mv[k * plan.segs + seg];
        return if (command == 0) null else command;
    }

    pub fn deinit(self: *TestRig) void {
        if (self.plan) |*pl| pl.deinit();
        if (self.dir) |*d| d.cleanup();
        self.patch.deinit();
        testing.allocator.free(self.vertices);
    }

    /// With a cell of capacitance behind an access resistance: the charging current in
    /// frame `i` of a protocol's sweep, after its step's start (and, the other way,
    /// after its end). Null: no such cell, or no sweep there.
    fn protocolEdge(self: *const TestRig, i: i64) ?struct { jump_pa: f64 } {
        const c = self.cell;
        if (c.cm <= 0 or c.ra <= 0 or self.run.run == 0) return null;
        const t = self.run.timing;
        const d = i - 1 - self.run.start;
        if (d < 0) return null;
        if (self.run.state == .stopped and i - 1 >= self.run.ended) return null;
        const k: usize = @intCast(@divFloor(d, @as(i64, @intCast(t.interval))));
        const off: usize = @intCast(@mod(d, @as(i64, @intCast(t.interval))));
        if (k >= self.run.sweeps or off < t.pre) return null;
        const mv = self.run_p.levelMv(k);
        const tau = c.cm * 1e-12 * (c.ra * c.rm / (c.ra + c.rm)) * 1e6;
        const jump = mv * (1 / c.ra - 1 / (c.ra + c.rm)) * 1000;
        const in_step = off < t.pre + t.step;
        const since = @as(f64, @floatFromInt(if (in_step) off - t.pre else off - t.pre - t.step)) / 20_000.0;
        return .{ .jump_pa = (if (in_step) jump else -jump) * @exp(-since / tau) };
    }

    /// The current at rest in frame `i`, in pA: the holding current, and the hum.
    fn restAt(self: *const TestRig, i: i64) f64 {
        return self.rest_pa + self.hum_pa * @sin(2 * std.math.pi * self.hum_hz * @as(f64, @floatFromInt(i)) / 20_000.0);
    }

    /// Frame `i`: the current and the command, as the 1401's ADC would give them.
    fn frame(self: *const TestRig, i: i64) [2]i16 {
        const c = self.cell;
        if (self.protocolLevel(i)) |mv| {
            // A protocol's step, into the cell as a plain resistance; with a capacitance
            // behind an access resistance, the charging current on top of it.
            var pa = mv / (c.ra + c.rm) * 1000 + c.noise * gaussian(@intCast(i)) + self.restAt(i);
            if (self.protocolEdge(i)) |e| pa += e.jump_pa;
            return .{ @intFromFloat(std.math.clamp(@round(pa / self.pa_per_v / v_per_count), -32768, 32767)), @intFromFloat(@round(mv / self.cmd_mv_per_v / v_per_count)) };
        }
        if (self.protocolEdge(i)) |e| {
            // After a protocol's step: the capacitance discharging (the tail).
            const pa = e.jump_pa + c.noise * gaussian(@intCast(i)) + self.restAt(i);
            return .{ @intFromFloat(std.math.clamp(@round(pa / self.pa_per_v / v_per_count), -32768, 32767)), 0 };
        }
        const half = self.period / 2;
        // The step shows from the sample after the period begins, as on the rig.
        const phase: usize = @intCast(@mod(i - self.origin - 1, @as(i64, @intCast(self.period))));
        const up = phase < half and self.step != 0;
        const step_mv = @as(f64, @floatFromInt(self.step)) * v_per_count * self.cmd_mv_per_v;
        var pa: f64 = 0;
        if (c.cm <= 0 or c.ra <= 0) {
            if (up) pa = step_mv / c.rm * 1000;
        } else if (self.step != 0) {
            const tau = c.cm * 1e-12 * (c.ra * c.rm / (c.ra + c.rm)) * 1e6;
            const since = @as(f64, @floatFromInt(if (phase < half) phase else phase - half)) / 20_000.0;
            const jump = step_mv * (1 / c.ra - 1 / (c.ra + c.rm)) * 1000 * @exp(-since / tau);
            pa = if (phase < half) step_mv / (c.ra + c.rm) * 1000 + jump else -jump;
        }
        pa += c.noise * gaussian(@intCast(i)) + self.restAt(i);
        return .{ @intFromFloat(std.math.clamp(@round(pa / self.pa_per_v / v_per_count), -32768, 32767)), if (up) self.step else 0 };
    }

    pub fn feed(self: *TestRig, seconds: f64) void {
        var block: [2 * 64]i16 = undefined;
        const end = self.n + @as(i64, @intFromFloat(seconds * 20_000));
        while (self.n < end) {
            const k: usize = @intCast(@min(64, end - self.n));
            for (0..k) |j| {
                const f = self.frame(self.n + @as(i64, @intCast(j)));
                block[2 * j] = f[0];
                block[2 * j + 1] = f[1];
            }
            self.patch.feed(self.n, block[0 .. 2 * k], 2);
            self.n += @intCast(k);
            if (self.run.state == .running) {
                const t = self.run.timing;
                const since = self.n - self.run.start;
                if (since > 0) self.run.begun = @intCast(@min(self.run.sweeps, @as(u64, @intCast(@divFloor(since - 1, @as(i64, @intCast(t.interval))) + 1))));
                const run_end = self.run.start + @as(i64, @intCast((self.run.sweeps - 1) * t.interval + t.sweep()));
                if (self.n >= run_end) {
                    self.run.state = .completed;
                    self.run.ended = run_end;
                }
                self.patch.protocolStatus(&self.run);
            }
        }
    }

    /// Draws a frame of 1400 by 870 and returns it as text (the caller frees it).
    fn draw(self: *TestRig) ![]u8 {
        return self.drawAt(1400, 870);
    }

    fn drawAt(self: *TestRig, w: u32, h: u32) ![]u8 {
        var batch: font.Batch = .{ .font = &self.face, .vertices = self.vertices };
        self.patch.draw(&batch, w, h, &self.notes, self.n);
        self.patch.drawStop(&batch, w);
        self.quads = batch.len / 6;
        // A full batch drops quads silently.
        try testing.expect(batch.len + 6 <= self.vertices.len);
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        errdefer out.deinit();
        _ = try display_mod.writeQuads(&out.writer, self.vertices[0..batch.len]);
        return out.toOwnedSlice();
    }

    /// A frame with the pointer at the middle of `box` and the left button pressed, then
    /// one more (what the press changed is drawn in the next).
    fn press(self: *TestRig, which: *const Box) !void {
        // Where the box is now.
        testing.allocator.free(try self.draw());
        const box = which.*;
        var in: Input = .{};
        in.clicks = 1;
        self.patch.input(&in, box[0] + box[2] / 2, box[1] + box[3] / 2);
        testing.allocator.free(try self.draw());
    }

    /// The single pulses of the last frame drawn: how many quads of the first trace's
    /// colour there are at each alpha below the mean's 255.
    fn dimAlphas(self: *const TestRig) [255]usize {
        var seen: [255]usize = @splat(0);
        const colour = traceColour(0);
        for (0..self.quads) |q| {
            const c = self.vertices[q * 6].colour;
            if (c[3] < 255 and std.mem.eql(u8, c[0..3], colour[0..3])) seen[c[3]] += 1;
        }
        return seen;
    }

    /// How many single pulses the last frame drew: each has an alpha of its own.
    fn dimPulses(self: *const TestRig) usize {
        var n: usize = 0;
        for (self.dimAlphas()) |quads| n += @intFromBool(quads > 0);
        return n;
    }

    fn keyAt(self: *TestRig, c: u8, x: f32, y: f32) void {
        var in: Input = .{};
        in.keys[0] = .{ .char = c };
        in.num_keys = 1;
        self.patch.input(&in, x, y);
    }

    /// Whether the frame has a text run that is exactly `string`.
    fn has(text: []const u8, string: []const u8) bool {
        var buf: [200]u8 = undefined;
        const needle = std.fmt.bufPrint(&buf, " \"{s}\"\n", .{string}) catch return false;
        return std.mem.indexOf(u8, text, needle) != null;
    }

    /// Whether some text run of the frame holds `part` (parts of one colour that follow
    /// one another are one run).
    fn says(text: []const u8, part: []const u8) bool {
        return std.mem.indexOf(u8, text, part) != null;
    }

    fn expectSays(text: []const u8, part: []const u8) !void {
        if (!says(text, part)) {
            std.debug.print("\"{s}\" is in no text of:\n{s}\n", .{ part, text });
            return error.TestUnexpectedResult;
        }
    }

    fn expectHas(text: []const u8, string: []const u8) !void {
        if (!has(text, string)) {
            std.debug.print("no text \"{s}\" in:\n{s}\n", .{ string, text });
            return error.TestUnexpectedResult;
        }
    }
};

test "bath: the pipette's resistance large, the levels marked, a point on the strip; the press writes a note" {
    var rig: TestRig = undefined;
    try rig.init();
    defer rig.deinit();
    // Before anything is measured: dashes, and nothing claimed.
    var text = try rig.draw();
    try TestRig.expectHas(text, "pipette resistance");
    try TestRig.expectHas(text, "\u{2013}");
    try testing.expect(!TestRig.has(text, "M?"));
    testing.allocator.free(text);

    rig.feed(2.0);
    text = try rig.draw();
    defer testing.allocator.free(text);
    const r = rig.patch.result.?;
    try testing.expect(r.ok and !r.fit_ok);
    try testing.expectApproxEqRel(5.0, r.resistance_mohm, 0.01);
    // The top bar, the three panels' titles and the column.
    try TestRig.expectHas(text, "dimna");
    try TestRig.expectHas(text, "simulated CED Power1401 20 kHz");
    try TestRig.expectHas(text, "Stop output   F12");
    try TestRig.expectHas(text, "Im1");
    try TestRig.expectHas(text, "test pulse +5 mV, 10 ms, 50 Hz");
    try TestRig.expectHas(text, "16 pulses and their mean");
    try TestRig.expectHas(text, "-5 ms");
    try TestRig.expectHas(text, "+15 ms");
    try TestRig.expectHas(text, "Vcmd1");
    try TestRig.expectHas(text, "Resistance");
    try TestRig.expectHas(text, "one point per 0.50 s (25 pulses)");
    // The read-out: 5 megohms (the frame font has no omega: "?"), nothing of a cell.
    try TestRig.expectHas(text, "pipette resistance");
    try TestRig.expectHas(text, "5.00");
    try TestRig.expectHas(text, "M?");
    try testing.expect(!TestRig.has(text, "Ra  access") and !TestRig.has(text, "seal resistance"));
    try TestRig.expectHas(text, "holding current");
    try TestRig.expectHas(text, "noise, rms");
    // 1638 counts of command are 4.9988 mV: 999.8 pA through 5 megohms.
    try TestRig.expectHas(text, "999.8 pA for 5.00 mV");
    try TestRig.expectHas(text, "999.8 pA");
    try TestRig.expectHas(text, "0.0 pA");
    try TestRig.expectHas(text, "5.00 M?"); // the strip's newest point
    try testing.expectEqual(3, rig.patch.history_len);
    // The scale took the step in: 2000 pA either way, 500 a division.
    try testing.expectEqual(2000.0, rig.patch.halfRange());
    try TestRig.expectHas(text, "500 pA/div");
    // The stop button is the puce, and nothing else is.
    var puce: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |l| {
        if (std.mem.startsWith(u8, l, "rect") and std.mem.indexOf(u8, l, "{ 204, 136, 153, 255 }") != null) puce += 1;
    }
    try testing.expectEqual(1, puce);

    // The bath button: a note with the value, once.
    try testing.expect(rig.patch.takeNote() == null);
    try rig.press(&rig.patch.stage_boxes[0]);
    try testing.expectEqualStrings("in bath 5.00 MOhm", rig.patch.takeNote().?);
    try testing.expect(rig.patch.takeNote() == null);
    try testing.expect(rig.patch.takeRequest() == null);
}

test "seal: gigohms and nothing to fit; whole cell then shows dashes until there is a cell, then its numbers" {
    var rig: TestRig = undefined;
    try rig.init();
    defer rig.deinit();
    rig.feed(1.2);
    // On the cell: the experimenter says so, and the seal forms.
    try rig.press(&rig.patch.stage_boxes[1]);
    try testing.expectEqual(Stage.seal, rig.patch.stage);
    try testing.expectEqualStrings("on the cell", rig.patch.takeNote().?);
    rig.cell = .{ .rm = 2000 };
    rig.feed(1.2);
    var text = try rig.draw();
    try TestRig.expectHas(text, "seal resistance");
    // 2.5 pA is 8 counts of the ADC: 2.05 gigohms as it reads.
    try testing.expectApproxEqRel(2000.0, rig.patch.result.?.resistance_mohm, 0.05);
    try TestRig.expectHas(text, "2.05");
    try TestRig.expectHas(text, "G?");
    // What it was in the bath is kept beside it.
    try TestRig.expectHas(text, "pipette in bath");
    try TestRig.expectHas(text, "5.00");
    try testing.expect(!rig.patch.result.?.fit_ok);
    testing.allocator.free(text);

    // Whole cell pressed with only a seal there: no access, membrane or capacitance is
    // made up, and the note has no value.
    try rig.press(&rig.patch.stage_boxes[2]);
    try testing.expectEqualStrings("whole cell", rig.patch.takeNote().?);
    text = try rig.draw();
    try TestRig.expectHas(text, "Ra  access");
    try TestRig.expectHas(text, "Rm  membrane");
    try TestRig.expectHas(text, "Cm  capacitance");
    var dashes: usize = 0;
    var at: usize = 0;
    while (std.mem.indexOfPos(u8, text, at, " \"\u{2013}\"\n")) |i| : (at = i + 1) dashes += 1;
    try testing.expectEqual(3, dashes);
    try testing.expect(!TestRig.has(text, "pF"));
    // The total is measured, and shown small.
    try TestRig.expectHas(text, "total resistance");
    try TestRig.expectHas(text, "2.05");
    testing.allocator.free(text);

    // Break-in: 10 megohms into 505 megohms and 34 pF.
    rig.cell = .{ .ra = 10, .rm = 505, .cm = 34 };
    rig.feed(1.2);
    const r = rig.patch.result.?;
    try testing.expect(r.fit_ok);
    try testing.expectApproxEqRel(10.0, r.access_mohm, 0.03);
    try testing.expectApproxEqRel(505.0, r.resistance_mohm - r.access_mohm, 0.03);
    try testing.expectApproxEqRel(34.0, r.capacitance_pf, 0.04);
    text = try rig.draw();
    defer testing.allocator.free(text);
    var b: [3][24]u8 = undefined;
    try TestRig.expectHas(text, ohms(&b[0], r.access_mohm).some.number);
    try TestRig.expectHas(text, ohms(&b[1], r.resistance_mohm - r.access_mohm).some.number);
    try TestRig.expectHas(text, std.fmt.bufPrint(&b[2], "{d:.1}", .{r.capacitance_pf}) catch unreachable);
    try TestRig.expectHas(text, "pF");
    try testing.expect(!TestRig.has(text, "\u{2013}"));
    // The transient is far off the scale that shows the steady step: drawn, clipped.
    try testing.expect(rig.patch.halfRange() <= 50);
    try rig.press(&rig.patch.stage_boxes[2]);
    var note_buf: [64]u8 = undefined;
    var v: [40]u8 = undefined;
    try testing.expectEqualStrings(std.fmt.bufPrint(&note_buf, "whole cell Ra {s}", .{fmtOhmsAscii(&v, r.access_mohm)}) catch unreachable, rig.patch.takeNote().?);
}

test "the pulse's controls: off and on by the buttons; the keys only with the pointer over the Cell column; within the limit" {
    var rig: TestRig = undefined;
    try rig.init();
    defer rig.deinit();
    rig.feed(1.0);
    testing.allocator.free(try rig.draw());
    const p = &rig.patch;
    try testing.expect(p.on and p.takeRequest() == null and p.sent == 0);

    // off: asked for, said, and with no pulse on the command the numbers go to dashes.
    try rig.press(&p.off_box);
    try testing.expectEqual(dimna.types.PulseCommand{ .on = false }, rig.take().?);
    try testing.expect(!p.on and !p.killed);
    rig.feed(1.2);
    var text = try rig.draw();
    try TestRig.expectHas(text, "off: DAC 0 is at 0 V");
    try TestRig.expectHas(text, "test pulse off");
    try TestRig.expectHas(text, "\u{2013}");
    try testing.expect(!TestRig.has(text, "5.00") and !TestRig.has(text, "M?"));
    // The traces go on, a sweep for every period of the 1401's.
    try testing.expectEqual(sweeps_shown, p.sweep_count);
    try TestRig.expectHas(text, "16 pulses and their mean");
    testing.allocator.free(text);

    // on: asked for with the amplitude and the period. Until the 1401 has it, and for
    // the samples up to where it had, nothing is measured.
    try rig.press(&p.on_box);
    try testing.expectEqual(dimna.types.PulseCommand{ .on = true, .amplitude_mv = 5, .period_ms = 20 }, p.request.?);
    rig.feed(1.2);
    try testing.expect(!p.result.?.ok);
    _ = rig.take().?;
    rig.feed(0.01);
    try testing.expect(p.settling);
    rig.feed(1.2);
    try testing.expect(!p.settling and p.result.?.ok);
    try testing.expectApproxEqRel(5.0, p.result.?.resistance_mohm, 0.01);

    // Keys with the pointer over the current's panel: nothing.
    const cur = p.current_box;
    for ("p[]-=") |c| rig.keyAt(c, cur[0] + 50, cur[1] + 50);
    try testing.expect(p.on and p.amplitude_mv == 5 and p.duration_ms == 10 and p.takeRequest() == null);
    // Over the Cell column: ] steps the amplitude up to what the DAC's limit allows (300
    // mV at 20 mV/V is 6 mV), and no further.
    const cx = p.cell_box[0] + 40;
    const cy = p.cell_box[1] + 300;
    try testing.expectEqual(6.0, p.maxAmplitude());
    rig.keyAt(']', cx, cy);
    try testing.expectEqual(dimna.types.PulseCommand{ .on = true, .amplitude_mv = 6, .period_ms = 20 }, rig.take().?);
    // Measured afresh from where the change was: no window holds 5 mV pulses and 6 mV
    // ones.
    rig.feed(0.6);
    try testing.expectApproxEqAbs(6.0, p.result.?.step_mv, 0.01);
    try testing.expectApproxEqRel(5.0, p.result.?.resistance_mohm, 0.01);
    rig.keyAt(']', cx, cy);
    try testing.expect(p.amplitude_mv == 6 and p.takeRequest() == null);
    for (0..5) |_| rig.keyAt('[', cx, cy);
    try testing.expectEqual(1.0, p.amplitude_mv);
    _ = p.takeRequest();
    // = and -: the step's duration, through what the 1401 can play (2 ms is 80 points a
    // period; 1 ms would be 40, too few; 200 ms is 8000).
    rig.keyAt('=', cx, cy);
    try testing.expectEqual(dimna.types.PulseCommand{ .on = true, .amplitude_mv = 1, .period_ms = 40 }, p.takeRequest().?);
    try testing.expectEqual(800, p.period);
    for (0..8) |_| rig.keyAt('-', cx, cy);
    try testing.expectEqual(2.0, p.duration_ms);
    for (0..12) |_| rig.keyAt('=', cx, cy);
    try testing.expectEqual(200.0, p.duration_ms);
    try testing.expectEqual(8000, p.period);
    // The longest pulse, drawn: 16 sweeps of 8000 points fit the batch.
    rig.period = 8000;
    rig.step = 327;
    rig.origin = rig.n;
    rig.feed(8.0);
    try testing.expectEqual(sweeps_shown, p.sweep_count);
    text = try rig.draw();
    try TestRig.expectHas(text, "test pulse +1 mV, 200 ms, 3 Hz");
    testing.allocator.free(text);
    // p: off, then on, as the buttons.
    rig.keyAt('p', cx, cy);
    try testing.expectEqual(dimna.types.PulseCommand{ .on = false }, p.takeRequest().?);
    // Off: a change is kept for when it is switched on, and asks for nothing now.
    rig.keyAt(']', cx, cy);
    try testing.expect(p.amplitude_mv == 2 and p.takeRequest() == null);
    // Ctrl or Alt with a key: not ours.
    var in: Input = .{ .ctrl = true };
    in.keys[0] = .{ .char = 'p' };
    in.num_keys = 1;
    p.input(&in, cx, cy);
    try testing.expect(!p.on and p.takeRequest() == null);
}

test "stop all stimulation: the button and F12 ask for off every time, and F12 is taken from the keys" {
    var rig: TestRig = undefined;
    try rig.init();
    defer rig.deinit();
    rig.feed(0.6);
    testing.allocator.free(try rig.draw());
    const p = &rig.patch;
    try rig.press(&p.stop_box);
    try testing.expectEqual(dimna.types.PulseCommand{ .on = false, .kill = true }, p.takeRequest().?);
    try testing.expect(!p.on and p.killed);
    // Already off: asked for again all the same.
    try rig.press(&p.stop_box);
    try testing.expectEqual(dimna.types.PulseCommand{ .on = false, .kill = true }, p.takeRequest().?);
    const said = try rig.draw();
    defer testing.allocator.free(said);
    try TestRig.expectHas(said, "Stopped (F12). On or Run starts sampling again: a gap.");
    // The press was the stop button's alone: no stage changed, no note.
    try testing.expect(p.stage == .bath and p.takeNote() == null);

    p.setOn(true);
    _ = p.takeRequest();
    var in: Input = .{};
    in.keys[0] = .{ .char = 'x' };
    in.keys[1] = .{ .named = .f12 };
    in.keys[2] = .{ .char = 'y' };
    in.num_keys = 3;
    p.takeStopKey(&in);
    try testing.expectEqual(2, in.num_keys);
    try testing.expect(in.keys[0].is('x') and in.keys[1].is('y'));
    try testing.expectEqual(dimna.types.PulseCommand{ .on = false, .kill = true }, rig.take().?);
    try testing.expect(!p.on);
    // The window being averaged when the pulse was switched off (the pulses go on a
    // moment longer, until the 1401 has the command) measures nothing: a dash.
    rig.feed(0.6);
    try testing.expect(!p.result.?.ok);
    const text = try rig.draw();
    defer testing.allocator.free(text);
    try TestRig.expectHas(text, "\u{2013}");
    // After a restart that started no output: off, and nothing asked.
    p.setOn(true);
    p.pulseStopped();
    try testing.expect(!p.on and p.takeRequest() == null);
}

test "the strip: a point for every measurement over 90 s, the notes as lines with their text; a gap starts afresh" {
    var rig: TestRig = undefined;
    try rig.init();
    defer rig.deinit();
    rig.cell = .{ .rm = 5, .noise = 8 };
    rig.feed(3.0);
    rig.notes.stamp(rig.n - 30 * 20_000, "on the cell", "");
    rig.notes.stamp(rig.n - 200 * 20_000, "long ago", "");
    const text = try rig.draw();
    defer testing.allocator.free(text);
    try TestRig.expectHas(text, "on the cell");
    try testing.expect(!TestRig.has(text, "long ago"));
    // The note's line: 30 s back of 90, across the strip's 924 pixels.
    var note_lines: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |l| {
        if (std.mem.startsWith(u8, l, "rect 616 ") and std.mem.indexOf(u8, l, "{ 255, 225, 120, 190 }") != null) note_lines += 1;
    }
    try testing.expectEqual(1, note_lines);
    try TestRig.expectHas(text, "10 G?");
    try TestRig.expectHas(text, "1 M?");
    try testing.expectEqual(5, rig.patch.history_len);
    // Samples that do not follow on (the pulse switched on: sampling started again): the
    // frames waiting are dropped, the points stay.
    rig.n += 3000;
    rig.origin = rig.n;
    rig.feed(1.0);
    try testing.expect(rig.patch.history_len >= 6);
    try testing.expect(rig.patch.result.?.ok);
    // A new run, numbered from 0 again: the strip starts empty.
    rig.n = 0;
    rig.origin = 0;
    rig.feed(0.2);
    try testing.expectEqual(0, rig.patch.history_len);
}

test "the wheel over the current's panel changes its scale by 1-2-5 steps" {
    var rig: TestRig = undefined;
    try rig.init();
    defer rig.deinit();
    rig.feed(1.0);
    testing.allocator.free(try rig.draw());
    try testing.expectEqual(2000.0, rig.patch.halfRange());
    var in: Input = .{ .scroll_y = -15 };
    const b = rig.patch.current_box;
    rig.patch.input(&in, b[0] + 100, b[1] + 100);
    testing.allocator.free(try rig.draw());
    try testing.expectEqual(1000.0, rig.patch.halfRange());
    // Over the column it is not the panel's.
    in = .{ .scroll_y = 15 };
    rig.patch.input(&in, rig.patch.cell_box[0] + 300, rig.patch.cell_box[1] + 500);
    testing.allocator.free(try rig.draw());
    try testing.expectEqual(1000.0, rig.patch.halfRange());
    try testing.expectEqual(1.0, stepValue(0));
    try testing.expectEqual(50.0, stepValue(5));
    try testing.expectEqual(2000.0, stepValue(10));
}

/// The rig's patch display drawn at 1400 by 870 and written as a frame named `name`.
fn writeFrameQuads(w: *std.Io.Writer, rig: *TestRig, name: []const u8) !void {
    var batch: font.Batch = .{ .font = &rig.face, .vertices = rig.vertices };
    rig.patch.mouse = .{ 1000, 400 };
    rig.patch.draw(&batch, 1400, 870, &rig.notes, rig.n);
    rig.patch.drawStop(&batch, 1400);
    try w.print("frame {s}\n", .{name});
    try writeQuadLines(w, rig.vertices[0..batch.len]);
}

/// A line for each quad of `vertices`, for a picture to be made of them outside the
/// tests: its four corners, its colour, and the glyph (-1: a plain rectangle).
pub fn writeQuadLines(w: *std.Io.Writer, vertices: []const font.Vertex) !void {
    var q: usize = 0;
    while (q < vertices.len / 6) : (q += 1) {
        const v = vertices[q * 6 ..][0..6];
        const glyph: i64 = if (v[0].uv[0] * font.atlas_size < 8) -1 else @intFromFloat(v[0].uv[0] * font.atlas_size - 8);
        try w.print("{d} {d} {d} {d} {d} {d} {d} {d} {d} {d} {d} {d} {d}\n", .{
            v[0].pos[0],    v[0].pos[1],    v[1].pos[0],    v[1].pos[1],    v[2].pos[0], v[2].pos[1], v[5].pos[0], v[5].pos[1],
            v[0].colour[0], v[0].colour[1], v[0].colour[2], v[0].colour[3], glyph,
        });
    }
}

test "a frame of each stage, written out when DIMNA_PATCH_FRAME_OUT names a file (for looking at the layout)" {
    const path = std.c.getenv("DIMNA_PATCH_FRAME_OUT") orelse return;
    var rig: TestRig = undefined;
    try rig.init();
    defer rig.deinit();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const stages = [_]struct { cell: Cell, stage: Stage, note: []const u8 }{
        .{ .cell = .{ .rm = 5, .noise = 8 }, .stage = .bath, .note = "in bath 5.00 MOhm" },
        .{ .cell = .{ .rm = 2000, .noise = 0.6 }, .stage = .seal, .note = "on the cell" },
        .{ .cell = .{ .ra = 10, .rm = 505, .cm = 34, .noise = 10 }, .stage = .whole_cell, .note = "whole cell Ra 10.0 MOhm" },
    };
    for (stages) |s| {
        rig.cell = s.cell;
        rig.patch.stage = s.stage;
        rig.notes.stamp(rig.n, s.note, "");
        rig.feed(20);
        try writeFrameQuads(&out.writer, &rig, @tagName(s.stage));
    }
    const file = try std.Io.Dir.cwd().createFile(testing.io, std.mem.span(path), .{});
    defer file.close(testing.io);
    try file.writeStreamingAll(testing.io, out.written());
}

test "frames of the overlay on a seal at steps of 10, 50 and 100 ms, written out when DIMNA_PATCH_OVERLAY_OUT names a file" {
    // The seal of the imitated 1401 (`--sim ced` with DIMNA_TEST_CED_CELL=seal): 2 gigohms,
    // 0.6 pA rms. Each duration as it comes by itself, and the longest with all 16 chosen.
    const path = std.c.getenv("DIMNA_PATCH_OVERLAY_OUT") orelse return;
    var rig: TestRig = undefined;
    try rig.init();
    defer rig.deinit();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    rig.cell = .{ .rm = 2000, .noise = 0.6 };
    rig.patch.stage = .seal;
    const p = &rig.patch;
    var name: [32]u8 = undefined;
    for ([_]f64{ 10, 50, 100 }) |ms| {
        while (p.duration_ms < ms) {
            p.stepDuration(1);
            _ = rig.take().?;
            rig.origin = rig.n;
        }
        rig.feed(12);
        try writeFrameQuads(&out.writer, &rig, try std.fmt.bufPrint(&name, "{d}ms", .{ms}));
    }
    for ([_]usize{ 16, 1, 0 }) |count| {
        p.overlay = count;
        try writeFrameQuads(&out.writer, &rig, try std.fmt.bufPrint(&name, "100ms-overlay{d}", .{count}));
    }
    const file = try std.Io.Dir.cwd().createFile(testing.io, std.mem.span(path), .{});
    defer file.close(testing.io);
    try file.writeStreamingAll(testing.io, out.written());
}

test "the overlaid pulses fade with age: the newest plain, the oldest barely there, over however many are overlaid" {
    try testing.expectEqual(90, overlayAlpha(0, 1));
    var sum16: usize = 0;
    for (overlay_choices[2..]) |count| {
        try testing.expectEqual(90, overlayAlpha(0, count));
        try testing.expectEqual(6, overlayAlpha(count - 1, count));
        // Each fainter than the one newer, by the same ratio (as near as whole alphas go).
        const ratio = std.math.pow(f64, 6.0 / 90.0, 1 / @as(f64, @floatFromInt(count - 1)));
        for (1..count) |age| {
            const newer: f64 = @floatFromInt(overlayAlpha(age - 1, count));
            const this: f64 = @floatFromInt(overlayAlpha(age, count));
            try testing.expect(this < newer);
            try testing.expectApproxEqAbs(90 * std.math.pow(f64, ratio, @floatFromInt(age)), this, 0.5);
        }
        if (count == 16) for (0..16) |age| {
            sum16 += overlayAlpha(age, 16);
        };
    }
    // Sixteen of them are under half of what sixteen at the old alpha of 70 were.
    try testing.expectEqual(513, sum16);
    try testing.expect(sum16 * 2 < 70 * 16);

    // Drawn: sixteen pulses at sixteen alphas, the newest's 90 and the oldest's 6 among
    // them, each pulse with as many quads as any other; the mean over them as it was.
    var rig: TestRig = undefined;
    try rig.init();
    defer rig.deinit();
    rig.cell = .{ .rm = 5, .noise = 8 };
    rig.feed(1.0);
    testing.allocator.free(try rig.draw());
    var seen = rig.dimAlphas();
    try testing.expectEqual(16, rig.dimPulses());
    try testing.expect(seen[90] > 0 and seen[6] > 0);
    for (0..16) |age| try testing.expectEqual(seen[90], seen[overlayAlpha(age, 16)]);
    // Four: the same fade over four, and they are the newest four.
    rig.patch.overlay = 4;
    const text = try rig.draw();
    defer testing.allocator.free(text);
    seen = rig.dimAlphas();
    try testing.expectEqual(4, rig.dimPulses());
    for ([_]u8{ 90, 36, 15, 6 }, 0..) |alpha, age| {
        try testing.expectEqual(alpha, overlayAlpha(age, 4));
        try testing.expect(seen[alpha] > 0);
    }
    try TestRig.expectHas(text, "the newest 4 of 16 pulses, and the mean of the 16");
    // Which pulse has which alpha: one sent wholly off the scale is not drawn. The newest
    // is the plainest, the fourth newest the faintest, and the fifth is not among them.
    const p = &rig.patch;
    const Case = struct { back: usize, gone: ?u8 };
    for ([_]Case{ .{ .back = 1, .gone = 90 }, .{ .back = 4, .gone = 6 }, .{ .back = 5, .gone = null } }) |case| {
        const row = p.sweeps[((p.sweep_head + sweeps_shown - case.back) % sweeps_shown) * p.period ..][0..p.period];
        const kept = try testing.allocator.dupe(f32, row);
        defer testing.allocator.free(kept);
        @memset(row, 1e9);
        testing.allocator.free(try rig.draw());
        seen = rig.dimAlphas();
        for ([_]u8{ 90, 36, 15, 6 }) |alpha| try testing.expectEqual(alpha != case.gone, seen[alpha] > 0);
        @memcpy(row, kept);
    }
    // The pulses are drawn the oldest first, and the mean after them all.
    var last_alpha: u8 = 0;
    const colour = traceColour(0);
    for (0..rig.quads) |q| {
        const c = rig.vertices[q * 6].colour;
        if (!std.mem.eql(u8, c[0..3], colour[0..3])) continue;
        try testing.expect(c[3] >= last_alpha);
        last_alpha = c[3];
    }
    try testing.expectEqual(255, last_alpha);
}

test "how many pulses are overlaid follows the step's duration until it is chosen; , and . choose, of the display only" {
    try testing.expectEqual(16, overlayDefault(1));
    try testing.expectEqual(16, overlayDefault(20));
    try testing.expectEqual(8, overlayDefault(50));
    try testing.expectEqual(4, overlayDefault(100));
    try testing.expectEqual(4, overlayDefault(200));

    var rig: TestRig = undefined;
    try rig.init();
    defer rig.deinit();
    rig.cell = .{ .rm = 5, .noise = 8 };
    rig.feed(1.0);
    var text = try rig.draw();
    const p = &rig.patch;
    const cx = p.cell_box[0] + 40;
    const cy = p.cell_box[1] + 300;
    // Not chosen: 16 at 10 ms, and the column says where the number comes from.
    try testing.expect(p.overlay == null);
    try testing.expectEqual(16, rig.dimPulses());
    try TestRig.expectHas(text, "overlay");
    try TestRig.expectHas(text, "16 pulses");
    try TestRig.expectHas(text, "by the step's duration");
    try TestRig.expectHas(text, "16 pulses and their mean");
    testing.allocator.free(text);

    // Longer steps: 16 still at 20 ms, 8 at 50, 4 at 100 and 200; and 16 again on the way
    // back. The mean is of 16 pulses throughout.
    const Step = struct { key: u8, ms: f64, shown: usize, column: []const u8, panel: []const u8 };
    for ([_]Step{
        .{ .key = '=', .ms = 20, .shown = 16, .column = "16 pulses", .panel = "16 pulses and their mean" },
        .{ .key = '=', .ms = 50, .shown = 8, .column = "8 pulses", .panel = "the newest 8 of 16 pulses, and the mean of the 16" },
        .{ .key = '=', .ms = 100, .shown = 4, .column = "4 pulses", .panel = "the newest 4 of 16 pulses, and the mean of the 16" },
        .{ .key = '=', .ms = 200, .shown = 4, .column = "4 pulses", .panel = "the newest 4 of 16 pulses, and the mean of the 16" },
        .{ .key = '-', .ms = 100, .shown = 4, .column = "4 pulses", .panel = "the newest 4 of 16 pulses, and the mean of the 16" },
        .{ .key = '-', .ms = 50, .shown = 8, .column = "8 pulses", .panel = "the newest 8 of 16 pulses, and the mean of the 16" },
        .{ .key = '-', .ms = 20, .shown = 16, .column = "16 pulses", .panel = "16 pulses and their mean" },
    }) |s| {
        rig.keyAt(s.key, cx, cy);
        try testing.expectEqual(s.ms, p.duration_ms);
        _ = rig.take().?;
        rig.origin = rig.n;
        rig.feed(s.ms * 2 / 1000 * 17);
        try testing.expectEqual(sweeps_shown, p.sweep_count);
        try testing.expectEqual(s.shown, p.overlayCount());
        text = try rig.draw();
        defer testing.allocator.free(text);
        try testing.expectEqual(s.shown, rig.dimPulses());
        try TestRig.expectHas(text, s.column);
        try TestRig.expectHas(text, s.panel);
        try TestRig.expectHas(text, "by the step's duration");
        try testing.expect(p.overlay == null);
    }

    // , and . with the pointer over the current's panel: nothing. Over the Cell column:
    // down and up through 0, 1, 2, 4, 8, 16, and no further either way. Nothing is asked
    // of the 1401 by any of it.
    const cur = p.current_box;
    for (",.") |c| rig.keyAt(c, cur[0] + 50, cur[1] + 50);
    try testing.expect(p.overlay == null);
    // At the top already: nothing changes, and nothing is chosen.
    rig.keyAt('.', cx, cy);
    try testing.expect(p.overlay == null);
    for ([_]usize{ 8, 4, 2, 1, 0, 0 }) |want| {
        rig.keyAt(',', cx, cy);
        try testing.expectEqual(want, p.overlay.?);
        testing.allocator.free(try rig.draw());
        try testing.expectEqual(want, rig.dimPulses());
    }
    text = try rig.draw();
    try TestRig.expectHas(text, "mean only");
    try TestRig.expectHas(text, "the mean of 16 pulses");
    try testing.expect(!TestRig.has(text, "by the step's duration"));
    testing.allocator.free(text);
    rig.keyAt('.', cx, cy);
    text = try rig.draw();
    try TestRig.expectHas(text, "1 pulse");
    try TestRig.expectHas(text, "the newest 1 of 16 pulses, and the mean of the 16");
    try testing.expectEqual(1, rig.dimPulses());
    try testing.expectEqual(1, p.overlay.?);
    testing.allocator.free(text);
    for ([_]usize{ 2, 4, 8, 16, 16 }) |want| {
        rig.keyAt('.', cx, cy);
        try testing.expectEqual(want, p.overlay.?);
    }
    try testing.expect(p.takeRequest() == null);
    // With Ctrl it is not ours.
    var in: Input = .{ .ctrl = true };
    in.keys[0] = .{ .char = ',' };
    in.num_keys = 1;
    p.input(&in, cx, cy);
    try testing.expectEqual(16, p.overlay.?);

    // Chosen: it holds through every duration, both ways.
    rig.keyAt(',', cx, cy);
    rig.keyAt(',', cx, cy);
    rig.keyAt(',', cx, cy);
    try testing.expectEqual(2, p.overlay.?);
    for ("===---") |c| {
        rig.keyAt(c, cx, cy);
        _ = rig.take().?;
        rig.origin = rig.n;
        rig.feed(p.duration_ms * 2 / 1000 * 17);
        testing.allocator.free(try rig.draw());
        try testing.expectEqual(2, p.overlayCount());
        try testing.expectEqual(2, rig.dimPulses());
    }
    try testing.expectEqual(20.0, p.duration_ms);
}

test "the overlay changes nothing that is measured: the same samples read the same with none overlaid as with sixteen" {
    var results: [2][]testpulse.Result = undefined;
    var means: [2][]f32 = undefined;
    for ([_]usize{ 16, 0 }, &results, &means) |count, *result, *mean| {
        var rig: TestRig = undefined;
        try rig.init();
        defer rig.deinit();
        rig.cell = .{ .ra = 10, .rm = 505, .cm = 34, .noise = 10 };
        rig.patch.overlay = count;
        var got: std.ArrayList(testpulse.Result) = .empty;
        errdefer got.deinit(testing.allocator);
        // Twenty-five pulses to a measurement, as ever: one every half second at 20 ms.
        for (0..42) |_| {
            rig.feed(0.1);
            testing.allocator.free(try rig.draw());
            if (rig.patch.windows > got.items.len) try got.append(testing.allocator, rig.patch.result.?);
        }
        try testing.expectEqual(8, rig.patch.windows);
        try testing.expectEqual(8, got.items.len);
        try testing.expectEqual(25, rig.patch.meter.average);
        try testing.expectEqual(8, rig.patch.history_len);
        result.* = try got.toOwnedSlice(testing.allocator);
        mean.* = try testing.allocator.dupe(f32, rig.patch.mean);
    }
    defer for (results, means) |r, m| {
        testing.allocator.free(r);
        testing.allocator.free(m);
    };
    try testing.expect(results[0][7].ok and results[0][7].fit_ok);
    for (results[0], results[1]) |a, b| try testing.expectEqual(a, b);
    // The bright trace is the mean of the 16 kept, whatever is drawn under it.
    try testing.expectEqualSlices(f32, means[0], means[1]);
}

test "when dimna starts the pulse is off and nothing is asked of the 1401; the traces draw all the same" {
    var rig: TestRig = undefined;
    try rig.init();
    defer rig.deinit();
    // As main.zig makes it: `init` alone.
    rig.patch.on = false;
    rig.step = 0;
    rig.cell = .{ .rm = 500, .noise = 9 };
    const p = &rig.patch;
    try testing.expect(!p.on and p.request == null);
    rig.feed(1.2);
    try testing.expect(p.takeRequest() == null and p.sent == 0);
    try testing.expectEqual(sweeps_shown, p.sweep_count);
    try testing.expect(!p.result.?.ok);
    // The scale found from the noise alone: 9 pA rms fits.
    try testing.expect(p.halfRange() >= 36 and p.halfRange() <= 100);
    const text = try rig.draw();
    defer testing.allocator.free(text);
    try TestRig.expectHas(text, "test pulse off");
    try TestRig.expectHas(text, "off: DAC 0 is at 0 V");
    try TestRig.expectHas(text, "16 pulses and their mean");
    try TestRig.expectHas(text, "\u{2013}");
    try testing.expect(!TestRig.has(text, "Stopped (F12)"));
    // Sweeps are cut where the 1401's periods are, pulse or none: on, the step is at
    // the edge line from the first sweep.
    try rig.press(&p.on_box);
    _ = rig.take().?;
    rig.feed(1.2);
    try testing.expectEqual(1, p.lag);
    try testing.expect(p.command[p.pre - 1] < 2.5 and p.command[p.pre] > 2.5);
    // Sampling started again elsewhere (after F12): the periods count from there.
    rig.origin = rig.n + 137;
    p.applied(p.sent, rig.n, rig.origin);
    rig.feed(1.2);
    try testing.expectEqual(1, p.lag);
    try testing.expect(p.command[p.pre - 1] < 2.5 and p.command[p.pre] > 2.5);
}

test "a long pulse on a wide scale: the traces never take the room the text needs" {
    // As it was found: whole cell, the step 50 ms, the current's scale widened until the
    // transients show whole. Sixteen sweeps of 512 columns each, none of them clipped
    // away any more, filled the batch, and what is drawn after them (the Cell column)
    // lost its text.
    var rig: TestRig = undefined;
    try rig.init();
    defer rig.deinit();
    rig.cell = .{ .ra = 10, .rm = 505, .cm = 34, .noise = 10 };
    rig.patch.stage = .whole_cell;
    const p = &rig.patch;
    rig.feed(1.0);
    testing.allocator.free(try rig.draw());
    const cx = p.cell_box[0] + 40;
    const cy = p.cell_box[1] + 300;
    for (0..2) |_| rig.keyAt('=', cx, cy);
    try testing.expectEqual(50.0, p.duration_ms);
    _ = rig.take().?;
    rig.feed(6.0);
    try testing.expectEqual(sweeps_shown, p.sweep_count);
    // The wheel, until 500 pA of transient fits.
    while (p.halfRange() < 1000) {
        var in: Input = .{ .scroll_y = 15 };
        p.input(&in, p.current_box[0] + 100, p.current_box[1] + 100);
        testing.allocator.free(try rig.draw());
    }
    for ([_][2]u32{ .{ 1400, 870 }, .{ 1920, 1080 }, .{ 3840, 2160 } }) |size| {
        const text = try rig.drawAt(size[0], size[1]);
        defer testing.allocator.free(text);
        // Everything of the Cell column, which is drawn after the traces.
        for ([_][]const u8{ "Ra  access", "Rm  membrane", "Cm  capacitance", "holding current", "noise, rms", "total resistance", "test pulse", "off", "on", "+5 mV", "50 ms", "overlay", "8 pulses", "by the step's duration", "Stop output   F12" }) |string| try TestRig.expectHas(text, string);
        try TestRig.expectHas(text, "+250 mV on DAC 0; limit \u{B1}300 mV (\u{B1}6 mV at the cell)");
        // And room to spare.
        try testing.expect(rig.quads + 500 <= rig.vertices.len / 6);
    }
}

test "the keypad's 7, 8 and 9 are the stage buttons, wherever the pointer is; the key summary is the patch display's own" {
    var rig: TestRig = undefined;
    try rig.init();
    defer rig.deinit();
    rig.feed(1.0);
    testing.allocator.free(try rig.draw());
    const p = &rig.patch;
    const named = struct {
        fn press(patch: *Patch, key: @import("window.zig").Key.Named, x: f32, y: f32, ctrl: bool) void {
            var in: Input = .{ .ctrl = ctrl };
            in.keys[0] = .{ .named = key };
            in.num_keys = 1;
            patch.input(&in, x, y);
        }
    }.press;
    // Over the current's panel, not the Cell column.
    const x = p.current_box[0] + 50;
    const y = p.current_box[1] + 50;
    named(p, .kp8, x, y, false);
    try testing.expectEqual(Stage.seal, p.stage);
    try testing.expectEqualStrings("on the cell", p.takeNote().?);
    named(p, .kp9, x, y, false);
    try testing.expectEqual(Stage.whole_cell, p.stage);
    try testing.expectEqualStrings("whole cell", p.takeNote().?);
    named(p, .kp7, x, y, false);
    try testing.expectEqual(Stage.bath, p.stage);
    try testing.expectEqualStrings("in bath 5.00 MOhm", p.takeNote().?);
    // No output is asked for by any of them; with Ctrl they are not the stage keys; and
    // the digits that type (above the letters, the notes' presets) are not either.
    try testing.expect(p.takeRequest() == null);
    named(p, .kp9, x, y, true);
    for ("789") |c| rig.keyAt(c, p.cell_box[0] + 40, p.cell_box[1] + 300);
    try testing.expect(p.stage == .bath and p.takeNote() == null);

    var batch: font.Batch = .{ .font = &rig.face, .vertices = rig.vertices };
    p.drawHelp(&batch, 1400, 870, 60, 12.5);
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    _ = try display_mod.writeQuads(&out.writer, rig.vertices[0..batch.len]);
    const text = out.written();
    for ([_][]const u8{ help_title, "F12", "keypad 7", "keypad 8", "keypad 9", "p", "[  ]", "-  =", ",  .", "?" }) |string| try TestRig.expectHas(text, string);
    for (help_keys) |k| try TestRig.expectHas(text, k[1]);
}

test "the first row names what is acquired from and nothing else; more instruments follow after a dot, while they fit" {
    var buf: [24]u8 = undefined;
    try testing.expectEqualStrings("20 kHz", fmtRate(&buf, 20_000));
    try testing.expectEqualStrings("12.5 kHz", fmtRate(&buf, 12_500));
    try testing.expectEqualStrings("19.23 kHz", fmtRate(&buf, 19230.769));
    try testing.expectEqualStrings("1 kHz", fmtRate(&buf, 1000));
    try testing.expectEqualStrings("500 Hz", fmtRate(&buf, 500));

    var rig: TestRig = undefined;
    try rig.init();
    defer rig.deinit();
    rig.feed(1.0);
    var text = try rig.draw();
    // As main.zig makes the title of the imitated 1401. No instrument that dimna does
    // not talk to, no time base, no frame rate, no choice of mode.
    try TestRig.expectHas(text, "dimna");
    try TestRig.expectHas(text, "simulated CED Power1401 20 kHz");
    try TestRig.expectHas(text, "Stop output   F12");
    for ([_][]const u8{ "700B", "Master-8", "fps", "extracellular", "patch", "ms/div" }) |absent| {
        try testing.expect(std.mem.indexOf(u8, text, absent) == null);
    }
    testing.allocator.free(text);

    // Appended, they are one run of text with the first, a dot between.
    const p = &rig.patch;
    p.addInstrument("an amplifier ch 1");
    p.addInstrument("a stimulator");
    text = try rig.draw();
    try TestRig.expectHas(text, "simulated CED Power1401 20 kHz \u{B7} an amplifier ch 1 \u{B7} a stimulator");
    testing.allocator.free(text);
    // Too narrow for them all: whole instruments are left out from the end, and the row
    // stops short of the stop button.
    text = try rig.drawAt(700, 700);
    try TestRig.expectHas(text, "simulated CED Power1401 20 kHz \u{B7} an amplifier ch 1");
    try testing.expect(std.mem.indexOf(u8, text, "a stimulator") == null);
    // (dimna, a gap, and 50 characters of 8 pixels.)
    try testing.expect(62 + 8 * @as(f32, 50) < p.stop_box[0]);
    testing.allocator.free(text);
    // No more than there is room to keep.
    for (0..8) |_| p.addInstrument("x");
    try testing.expectEqual(max_instruments, p.num_instruments);
}

test "the second row: Record and Stop recording ask as the control window's buttons do, and the row says the recording's state" {
    var rig: TestRig = undefined;
    try rig.init();
    defer rig.deinit();
    rig.feed(1.0);
    const p = &rig.patch;
    // Not recording, the disk not yet looked at.
    var text = try rig.draw();
    try TestRig.expectHas(text, "Record");
    try TestRig.expectSays(text, "not recording");
    try testing.expect(!TestRig.has(text, "Stop recording") and std.mem.indexOf(u8, text, "GB free") == null);
    testing.allocator.free(text);
    // The disk, as the control window's line has it.
    p.rec.disk = .{ .seconds = 267 * 3600, .free_bytes = 87_000_000_000 };
    text = try rig.draw();
    try TestRig.expectSays(text, "not recording");
    try TestRig.expectSays(text, "disk: 87.0 GB free, about 267 h 0 min at this layout");
    testing.allocator.free(text);

    // A press on Record: the control window's edit, once. Nothing is asked of the 1401.
    try testing.expect(p.takeEdit() == null);
    try rig.press(&p.record_box);
    try testing.expectEqual(control.Edit{ .record = true }, p.takeEdit().?);
    try testing.expect(p.takeEdit() == null and p.takeRequest() == null and p.takeNote() == null);
    // The row does not change until the recording does: it says what it is told.
    text = try rig.draw();
    try TestRig.expectSays(text, "not recording");
    testing.allocator.free(text);

    // Recording: the clock, how far the disk is behind, the gaps, and the disk.
    p.rec.state = .recording;
    p.rec.seconds = 83;
    text = try rig.draw();
    try TestRig.expectHas(text, "Stop recording");
    try TestRig.expectSays(text, "REC 1:23");
    try TestRig.expectSays(text, "disk is 0.0 s behind");
    try TestRig.expectSays(text, "no gaps");
    try TestRig.expectSays(text, "disk: 87.0 GB free, about 267 h 0 min at this layout");
    try testing.expect(!TestRig.has(text, "Record") and !TestRig.says(text, "not recording"));
    testing.allocator.free(text);
    try rig.press(&p.record_box);
    try testing.expectEqual(control.Edit{ .record = false }, p.takeEdit().?);
    // Behind, and gaps: said in the warning colour.
    p.rec.behind_s = 2.5;
    p.rec.gaps = 2;
    text = try rig.draw();
    try TestRig.expectSays(text, "disk is 2.5 s behind");
    try TestRig.expectSays(text, "2 gaps");
    try testing.expect(!TestRig.says(text, "no gaps"));
    var warn_buf: [64]u8 = undefined;
    try TestRig.expectSays(text, try std.fmt.bufPrint(&warn_buf, "{any} \"disk is 2.5 s behind\"", .{theme.text_warn}));
    try TestRig.expectSays(text, try std.fmt.bufPrint(&warn_buf, "{any} \"2 gaps\"", .{theme.text_warn}));
    testing.allocator.free(text);

    // Being finished: nothing to press.
    p.rec.state = .stopping;
    text = try rig.draw();
    try TestRig.expectSays(text, "finishing the recording");
    try TestRig.expectSays(text, "REC 1:23");
    try testing.expect(!TestRig.has(text, "Record") and !TestRig.has(text, "Stop recording"));
    try testing.expectEqual(Box{ 0, 0, 0, 0 }, p.record_box);
    testing.allocator.free(text);
    // Ended: where it was saved, after the disk.
    p.rec = .{ .state = .idle, .disk = p.rec.disk };
    p.rec.setNote("saved 1:23 in /data/2026-12-11_10-00-00", .{});
    text = try rig.draw();
    try TestRig.expectHas(text, "Record");
    try TestRig.expectSays(text, "not recording");
    try TestRig.expectSays(text, "saved 1:23 in /data/2026-12-11_10-00-00");
    testing.allocator.free(text);
    // Failed: said, with why, and Record is there to try again.
    p.rec.state = .failed;
    p.rec.setNote("could not create the folder", .{});
    text = try rig.draw();
    try TestRig.expectHas(text, "Record");
    try TestRig.expectSays(text, "RECORDING FAILED");
    try TestRig.expectSays(text, "could not create the folder");
    testing.allocator.free(text);

    // A narrow display: the row's text ends before Notes, whole parts left out from the
    // end, and the button and the clock are always there.
    p.rec = .{ .state = .recording, .seconds = 83, .disk = p.rec.disk };
    for ([_]u32{ 1400, 1000, 760, 560 }) |width| {
        text = try rig.drawAt(width, 700);
        defer testing.allocator.free(text);
        try TestRig.expectHas(text, "Stop recording");
        try TestRig.expectSays(text, "REC 1:23");
        try testing.expect(p.row_text_end <= p.notes_box[0] - 16);
        try testing.expect(p.notes_box[0] + p.notes_box[2] <= @as(f32, @floatFromInt(width)));
        // (At 1000 the line about the disk is what no longer fits; not recording, it does.)
        try testing.expectEqual(width >= 1400, TestRig.says(text, "disk: 87.0 GB free, about 267 h 0 min at this layout"));
        try testing.expectEqual(width >= 760, TestRig.says(text, "no gaps"));
    }
}

test "the second row's Notes opens the notes in the column: the stage notes and typed ones alike, the presets, and a button that opens one" {
    var rig: TestRig = undefined;
    try rig.init();
    defer rig.deinit();
    rig.feed(1.0);
    const p = &rig.patch;
    var text = try rig.draw();
    // Closed: the heading alone.
    try TestRig.expectHas(text, "\u{25B8} Notes");
    try testing.expect(!TestRig.has(text, "type a note   /"));
    try testing.expectEqual(Box{ 0, 0, 0, 0 }, p.note_open_box);
    testing.allocator.free(text);

    // A stage button's note and a typed one, saved the same way.
    try rig.press(&p.stage_boxes[0]);
    rig.notes.stamp(40_000, p.takeNote().?, "");
    rig.notes.stamp(60_000, "gave suction", "");
    try rig.press(&p.notes_box);
    try testing.expect(p.notes_open);
    text = try rig.draw();
    try TestRig.expectHas(text, "\u{25BE} Notes");
    try TestRig.expectHas(text, "type a note   /");
    // With no preset: how a note is typed, as the control window says it.
    try TestRig.expectHas(text, "on the display: / types a note, Enter saves it");
    // The newest first, each with its time (20 kHz: 60 000 is 3 s).
    try TestRig.expectHas(text, "0:03  gave suction");
    try TestRig.expectHas(text, "0:02  in bath 5.00 MOhm");
    try testing.expect(std.mem.indexOf(u8, text, "gave suction").? < std.mem.indexOf(u8, text, "0:02  in bath").?);
    testing.allocator.free(text);

    // The button: asks for a note to be opened, once; main.zig opens it as / does.
    try rig.press(&p.note_open_box);
    try testing.expect(p.takeNoteOpen() and !p.takeNoteOpen());
    rig.notes.open(80_000);
    text = try rig.draw();
    // While it is typed the row says so, and the notes too.
    var typing: usize = 0;
    var at: usize = 0;
    while (std.mem.indexOfPos(u8, text, at, " \"typing a note\"\n")) |i| : (at = i + 1) typing += 1;
    try testing.expectEqual(2, typing);
    testing.allocator.free(text);
    rig.notes.editing = false;

    // Presets: buttons, and a press is the control window's edit.
    rig.notes.presets[1].len = 5;
    @memcpy(rig.notes.presets[1].buf[0..5], "break");
    text = try rig.draw();
    try TestRig.expectHas(text, "2 break");
    try testing.expect(!TestRig.has(text, "on the display: / types a note, Enter saves it"));
    // Where the button is: its text's run begins 9 pixels inside it.
    const line_start = std.mem.lastIndexOfScalar(u8, text[0..std.mem.indexOf(u8, text, " \"2 break\"\n").?], '\n').? + 1;
    var fields = std.mem.tokenizeScalar(u8, text[line_start..], ' ');
    _ = fields.next();
    const bx = try std.fmt.parseFloat(f32, fields.next().?);
    const by = try std.fmt.parseFloat(f32, fields.next().?);
    testing.allocator.free(text);
    var in: Input = .{};
    in.clicks = 1;
    p.input(&in, bx + 4, by + 4);
    testing.allocator.free(try rig.draw());
    try testing.expectEqual(control.Edit{ .note_preset = 2 }, p.takeEdit().?);
    try testing.expect(p.takeEdit() == null and p.takeRequest() == null);

    // Closed again by the same heading; nothing of the Cell column moved for it.
    const on_box = p.on_box;
    try rig.press(&p.notes_box);
    try testing.expect(!p.notes_open);
    try testing.expectEqual(on_box, p.on_box);
    // At every size the open notes leave the Cell column's text whole.
    p.notes_open = true;
    for ([_][2]u32{ .{ 1400, 870 }, .{ 1000, 700 } }) |size| {
        text = try rig.drawAt(size[0], size[1]);
        defer testing.allocator.free(text);
        for ([_][]const u8{ "pipette resistance", "holding current", "test pulse", "overlay", "type a note   /", "2 break", "0:03  gave suction" }) |string| try TestRig.expectHas(text, string);
    }
}

test "the key summary also says the time base and the frame rate, which the rows along the top leave out" {
    var rig: TestRig = undefined;
    try rig.init();
    defer rig.deinit();
    const help = struct {
        fn text(r: *TestRig, fps: ?u64) ![]u8 {
            var batch: font.Batch = .{ .font = &r.face, .vertices = r.vertices };
            r.patch.drawHelp(&batch, 1400, 870, fps, 12.5);
            var out: std.Io.Writer.Allocating = .init(testing.allocator);
            errdefer out.deinit();
            _ = try display_mod.writeQuads(&out.writer, r.vertices[0..batch.len]);
            return out.toOwnedSlice();
        }
    }.text;
    var text = try help(&rig, 60);
    try TestRig.expectHas(text, "time base");
    try TestRig.expectHas(text, "20 ms across the current and the command (5 ms before the step to 15 after)");
    try TestRig.expectHas(text, "frame rate");
    try TestRig.expectHas(text, "60 frames a second, 12.5 ms behind acquisition");
    try TestRig.expectHas(text, "(Record has no key: the button in the second row, or the control window's)");
    testing.allocator.free(text);
    // A longer step, and before a frame rate is known.
    rig.patch.stepDuration(1);
    rig.patch.stepDuration(1);
    text = try help(&rig, null);
    try TestRig.expectHas(text, "100 ms across the current and the command (25 ms before the step to 75 after)");
    try TestRig.expectHas(text, "not measured yet");
    testing.allocator.free(text);
}

test "the amplitude steps from the limit down through +1 and -1 to minus the limit; a step downwards is measured, drawn and noted as the same cell" {
    var rig: TestRig = undefined;
    try rig.init();
    defer rig.deinit();
    const p = &rig.patch;
    // 500 mV at the DAC, 20 mV at the cell for a volt: 10 mV either way.
    p.o.dac_limit_mv = 500;
    try testing.expectEqual(10.0, p.maxAmplitude());
    rig.cell = .{ .ra = 10, .rm = 505, .cm = 34 };
    rig.feed(1.2);
    testing.allocator.free(try rig.draw());
    const cx = p.cell_box[0] + 40;
    const cy = p.cell_box[1] + 300;

    // What the cell reads at +5, and the whole-cell note of it.
    const up = p.result.?;
    try testing.expect(up.ok and up.fit_ok);
    try rig.press(&p.stage_boxes[2]);
    var note_buf: [80]u8 = undefined;
    const note_up = try std.fmt.bufPrint(&note_buf, "{s}", .{p.takeNote().?});
    var text = try rig.draw();
    var label_buf: [64]u8 = undefined;
    try TestRig.expectHas(text, try std.fmt.bufPrint(&label_buf, "{d:.1} pA for 5.00 mV", .{up.step_pa}));
    try TestRig.expectHas(text, "+5.00 mV");
    try TestRig.expectHas(text, "+5 mV");
    try TestRig.expectHas(text, "test pulse +5 mV, 10 ms, 50 Hz");
    testing.allocator.free(text);

    // ] up to +10 and not beyond: the eleventh asks for nothing.
    for (0..5) |_| {
        rig.keyAt(']', cx, cy);
        _ = rig.take().?;
    }
    try testing.expectEqual(10.0, p.amplitude_mv);
    rig.keyAt(']', cx, cy);
    try testing.expect(p.amplitude_mv == 10 and p.takeRequest() == null);
    rig.feed(0.6);
    try testing.expectApproxEqAbs(10.0, p.result.?.step_mv, 0.01);
    try testing.expectApproxEqRel(up.resistance_mohm, p.result.?.resistance_mohm, 0.01);

    // [ down: 9 ... 1, then -1 (never 0), ... -10, each asked for as it is.
    var want: f64 = 9;
    while (want >= -10) : (want -= 1) {
        if (want == 0) continue;
        rig.keyAt('[', cx, cy);
        try testing.expectEqual(dimna.types.PulseCommand{ .on = true, .amplitude_mv = want, .period_ms = 20 }, rig.take().?);
        if (want == 1 or want == -1 or want == -5) {
            rig.feed(0.8);
            const r = p.result.?;
            errdefer std.debug.print("at {d} mV: {any}\n", .{ want, r });
            // The same cell, the step and its current with the step's sign.
            try testing.expect(r.ok and r.fit_ok);
            try testing.expectApproxEqAbs(want, r.step_mv, 0.01);
            try testing.expect((r.step_pa < 0) == (want < 0));
            // (1 mV is 1.9 pA, read in counts of 0.3 pA with no noise to dither them.)
            const tol: f64 = if (@abs(want) == 1) 0.1 else 0.03;
            try testing.expectApproxEqRel(up.resistance_mohm, r.resistance_mohm, tol);
            try testing.expectApproxEqRel(up.access_mohm, r.access_mohm, tol);
            try testing.expectApproxEqRel(up.capacitance_pf, r.capacitance_pf, tol);
            try testing.expectApproxEqAbs(up.holding_pa, r.holding_pa, 0.3);
        }
        if (want == -5) {
            // Drawn: the signs written, the limit as it is, the scale about the step.
            text = try rig.draw();
            defer testing.allocator.free(text);
            const r = p.result.?;
            try testing.expect(r.step_pa < -9.6 and r.step_pa > -9.9);
            try TestRig.expectHas(text, try std.fmt.bufPrint(&label_buf, "{d:.1} pA for -5.00 mV", .{r.step_pa}));
            try TestRig.expectHas(text, "-5.00 mV");
            try TestRig.expectHas(text, "0 mV");
            try TestRig.expectHas(text, "-5 mV");
            try TestRig.expectHas(text, "test pulse -5 mV, 10 ms, 50 Hz");
            try TestRig.expectHas(text, "-250 mV on DAC 0; limit \u{B1}500 mV (\u{B1}10 mV at the cell)");
            try TestRig.expectHas(text, "0.0 pA");
            try TestRig.expectHas(text, try std.fmt.bufPrint(&label_buf, "{d:.1} pA", .{r.holding_pa + r.step_pa}));
            try testing.expectEqual(sweeps_shown, p.sweep_count);
            // The sweeps are cut where the step begins: the mean's command is at the
            // step's level just after `pre` and at 0 just before.
            try testing.expect(p.command[p.pre + 2] < -4.9 and @abs(p.command[p.pre - 2]) < 0.05);
            // The whole-cell note says the same of the same cell.
            try rig.press(&p.stage_boxes[2]);
            try testing.expectEqualStrings(note_up, p.takeNote().?);
        }
    }
    try testing.expectEqual(-10.0, p.amplitude_mv);
    rig.keyAt('[', cx, cy);
    try testing.expect(p.amplitude_mv == -10 and p.takeRequest() == null);
    rig.feed(0.8);
    try testing.expectApproxEqAbs(-10.0, p.result.?.step_mv, 0.01);
    try testing.expectApproxEqRel(up.resistance_mohm, p.result.?.resistance_mohm, 0.01);
    // A longer step at -10, and back up through -1 to +1.
    rig.keyAt('=', cx, cy);
    try testing.expectEqual(dimna.types.PulseCommand{ .on = true, .amplitude_mv = -10, .period_ms = 40 }, rig.take().?);
    rig.origin = rig.n;
    rig.feed(1.5);
    try testing.expect(p.result.?.ok and p.result.?.fit_ok and p.result.?.step_samples == 400);
    try testing.expectApproxEqRel(up.resistance_mohm, p.result.?.resistance_mohm, 0.01);
    for (0..10) |_| {
        rig.keyAt(']', cx, cy);
        _ = rig.take().?;
    }
    try testing.expectEqual(1.0, p.amplitude_mv);
    rig.feed(1.5);
    try testing.expectApproxEqAbs(1.0, p.result.?.step_mv, 0.01);
    // With no limit set there is nothing to step to.
    p.o.dac_limit_mv = 0;
    rig.keyAt('[', cx, cy);
    try testing.expect(p.amplitude_mv == 1 and p.takeRequest() == null);
}

const bad_protocol = "name = \"broken\"\nkind = \"steps\"\nstp_mv = 2\n";
const far_protocol = "name = \"too far\"\nkind = \"steps\"\nfirst_mv = -9\nstep_mv = 2\ncount = 11\npre_ms = 20\nstep_ms = 100\npost_ms = 80\ninterval_ms = 500\n";

test "the Protocol section: without a folder it says where a protocol file goes; with one it lists the files; one with a mistake is listed, says its mistake, and is never run" {
    var rig: TestRig = undefined;
    try rig.init();
    defer rig.deinit();
    rig.cell = .{ .rm = 500 };
    const p = &rig.patch;
    // No folder is read without one being given: the tests never look in the real one.
    try testing.expect(p.io == null and p.library.missing and p.library.n == 0);
    const some = "/nowhere/dimna-protocols";
    @memcpy(p.dir_buf[0..some.len], some);
    p.dir_len = some.len;
    rig.feed(0.3);
    var text = try rig.draw();
    try TestRig.expectHas(text, "Protocol");
    try TestRig.expectSays(text, "There is no folder /nowhere/dimna-protocols: put a");
    try testing.expect(!TestRig.has(text, "Run"));
    testing.allocator.free(text);
    p.runProtocol();
    try testing.expect(p.takeProtocol() == null);

    // A folder with a protocol, a file with a mistake, and a file that is no protocol
    // file at all (not .toml: not listed).
    try rig.useProtocols(&.{ .{ "iv-steps.toml", protocol.example }, .{ "broken.toml", bad_protocol }, .{ "notes.txt", "x" } });
    try testing.expectEqual(2, p.library.n);
    // In the order of the files' names: the broken one is first, and chosen.
    text = try rig.draw();
    try TestRig.expectHas(text, "broken.toml");
    try TestRig.expectSays(text, "broken.toml cannot be run: line 3: a protocol file has");
    try TestRig.expectSays(text, "no key 'stp_mv' (it is given 2) (did you mean");
    testing.allocator.free(text);
    try rig.press(&p.run_box);
    try testing.expect(p.takeProtocol() == null and !p.protocolRunning());
    try testing.expectEqual(Screen.sealing, p.view);

    // The next: a protocol, by its name, with what it plays.
    p.chooseProtocol(1);
    text = try rig.draw();
    try TestRig.expectHas(text, "IV steps");
    try TestRig.expectHas(text, "11 sweeps, -10 to +10 mV, 100 ms, every 500 ms");
    try TestRig.expectHas(text, "as iv-steps.toml has them (2 of 2)");
    testing.allocator.free(text);

    // A file put there later is found by reload; the one chosen stays chosen. The
    // folder holds what was put there and nothing else: it is only read.
    try rig.dir.?.dir.writeFile(testing.io, .{ .sub_path = "a-first.toml", .data = far_protocol });
    try rig.press(&p.reload_box);
    try testing.expectEqual(3, p.library.n);
    try testing.expectEqualStrings("IV steps", p.chosenEntry().?.label());
    var it = rig.dir.?.dir.iterate();
    var files: usize = 0;
    while (try it.next(testing.io)) |_| files += 1;
    try testing.expectEqual(4, files);
}

test "Run: the pulse goes off, the sweeps are drawn from their first samples with the newest bright; when it is over , and . choose the bright one, and the family's slope is said" {
    var rig: TestRig = undefined;
    try rig.init();
    defer rig.deinit();
    rig.cell = .{ .rm = 500 };
    try rig.useProtocols(&.{.{ "iv-steps.toml", protocol.example }});
    const p = &rig.patch;
    p.rec.state = .recording;
    rig.feed(0.5);
    testing.allocator.free(try rig.draw());
    try testing.expect(p.on and p.view == .sealing);

    try rig.press(&p.run_box);
    try testing.expect(p.protocolRunning() and !p.on);
    // Nothing is asked of the pulse: the 1401's source switches it off for the run.
    try testing.expect(p.takeRequest() == null);
    rig.takeProtocol();
    try testing.expectEqual(1, rig.runs_asked);
    try testing.expectEqualStrings("IV steps", rig.asked.?.run.p.name());
    try testing.expectEqual(Screen.steps, p.view);
    // A second press while it runs asks nothing.
    try rig.press(&p.run_box);
    try testing.expect(p.takeProtocol() == null);

    // Into the fourth sweep's step.
    rig.feed(0.1 + 3 * 0.5 + 0.07);
    var text = try rig.draw();
    try TestRig.expectHas(text, "sweep 4 of 11");
    try TestRig.expectHas(text, "4 of 11 sweeps");
    try TestRig.expectHas(text, "protocol \"IV steps\"");
    // The fourth is the bright one, not yet measured; the third was.
    try TestRig.expectHas(text, "sweep 4: -4 mV");
    try testing.expect(!TestRig.says(text, "NOT RECORDING"));
    try TestRig.expectSays(text, "the test pulse was on: it is off,");
    testing.allocator.free(text);
    try testing.expectEqual(3, p.family.?.measuredCount());
    // Three dim sweeps under it: quads of the trace's colour at the dim alpha.
    try testing.expect(rig.dimAlphas()[70] > 0);

    rig.feed(4.5);
    try testing.expectEqual(protocol.State.completed, p.proto.state);
    text = try rig.draw();
    try TestRig.expectHas(text, "completed: 11 sweeps");
    try TestRig.expectHas(text, "sweep 11: +10 mV, 20.1 pA");
    try TestRig.expectSays(text, "slope of the family  501 M");
    try TestRig.expectHas(text, "(11 sweeps, 1.998 pA/mV)");
    testing.allocator.free(text);
    // The pulse stays off after the run.
    try testing.expect(!p.on and p.takeRequest() == null);

    // , and . with the pointer over the panels (not the Cell column): the bright sweep.
    const x = p.current_box[0] + 50;
    const y = p.current_box[1] + 50;
    const overlay = p.overlayCount();
    for (0..7) |_| rig.keyAt(',', x, y);
    try testing.expectEqual(3, p.shownSweep().?);
    text = try rig.draw();
    try TestRig.expectHas(text, "sweep 4: -4 mV, -7.9 pA");
    try TestRig.expectHas(text, "-4 mV");
    testing.allocator.free(text);
    rig.keyAt('.', x, y);
    try testing.expectEqual(4, p.shownSweep().?);
    // Over the Cell column the same, and the pulses' overlay is left alone.
    const cx = p.cell_box[0] + 40;
    const cy = p.cell_box[1] + 300;
    rig.keyAt('.', cx, cy);
    try testing.expectEqual(5, p.shownSweep().?);
    try testing.expectEqual(overlay, p.overlayCount());
    // The ends hold.
    for (0..20) |_| rig.keyAt(',', x, y);
    try testing.expectEqual(0, p.shownSweep().?);
    for (0..20) |_| rig.keyAt('.', x, y);
    try testing.expectEqual(10, p.shownSweep().?);
    // Nothing of this was asked of the 1401.
    try testing.expect(p.takeRequest() == null and p.takeProtocol() == null);

    // Back to the test pulse's screen by its button: there , and . are the overlay's
    // again, with the pointer over the Cell column only, and the bright sweep stays.
    try rig.press(&p.view_boxes[0]);
    try testing.expectEqual(Screen.sealing, p.view);
    rig.keyAt(',', x, y);
    try testing.expectEqual(overlay, p.overlayCount());
    rig.keyAt(',', cx, cy);
    try testing.expect(p.overlayCount() < overlay);
    try testing.expectEqual(10, p.shownSweep().?);
    // And to the sweeps again: the family is still there.
    try rig.press(&p.view_boxes[1]);
    text = try rig.draw();
    try TestRig.expectHas(text, "sweep 11: +10 mV, 20.1 pA");
    testing.allocator.free(text);
    // Switching the pulse on shows its screen, and asks for the pulse.
    try rig.press(&p.on_box);
    try testing.expect(p.view == .sealing and p.on and p.takeRequest().?.on);
}

test "a protocol with a level beyond the limit is refused in the window: it says which level and what the limit allows, and nothing is asked of the 1401" {
    var rig: TestRig = undefined;
    try rig.init();
    defer rig.deinit();
    try rig.useProtocols(&.{.{ "too-far.toml", far_protocol }});
    const p = &rig.patch;
    rig.feed(0.3);
    try rig.press(&p.run_box);
    try testing.expect(p.takeProtocol() == null and !p.protocolRunning());
    // The pulse is left as it was, and the screen.
    try testing.expect(p.on and p.view == .sealing and p.takeRequest() == null);
    const text = try rig.draw();
    defer testing.allocator.free(text);
    // Said before Run was pressed, and Run is flat.
    try TestRig.expectSays(text, "Run is off: sweep 11 is +11 mV");
    try testing.expect(!p.canRun());
    try TestRig.expectSays(text, "dac_limit_mv = 500");
}

test "a run while nothing is recorded says so plainly; Stop ends it at its sweep; the pulse switched on in a run shows the pulse's screen; F12 is asked as ever" {
    var rig: TestRig = undefined;
    try rig.init();
    defer rig.deinit();
    rig.cell = .{ .rm = 500 };
    try rig.useProtocols(&.{.{ "iv-steps.toml", protocol.example }});
    const p = &rig.patch;
    rig.feed(0.3);
    try rig.press(&p.run_box);
    rig.takeProtocol();
    rig.feed(0.1 + 3 * 0.5 + 0.07);
    var text = try rig.draw();
    try TestRig.expectHas(text, "NOT RECORDING: this run is not kept");
    testing.allocator.free(text);
    try rig.press(&p.proto_stop_box);
    rig.takeProtocol();
    try testing.expect(rig.asked.? == .stop);
    rig.feed(1.0);
    text = try rig.draw();
    try TestRig.expectHas(text, "stopped at sweep 4 of 11: Stop was pressed");
    try TestRig.expectHas(text, "not recording: that run was not kept");
    testing.allocator.free(text);
    // The sweep cut short is drawn as far as it went, and not measured.
    try testing.expectEqual(3, p.family.?.measuredCount());
    try testing.expectEqual(3, p.shownSweep().?);
    try testing.expect(!p.on);

    // A second run; F12 in it: the kill is asked of the pulse's path, as ever.
    try rig.press(&p.run_box);
    rig.takeProtocol();
    try testing.expectEqual(2, rig.runs_asked);
    rig.feed(0.4);
    var in: Input = .{};
    in.keys[0] = .{ .named = .f12 };
    in.num_keys = 1;
    p.takeStopKey(&in);
    const cmd = p.takeRequest().?;
    try testing.expect(!cmd.on and cmd.kill);
    try testing.expect(p.killed);
    // And after it Run asks again (the 1401's source starts sampling again for it).
    rig.run.state = .stopped;
    rig.run.reason = .kill;
    rig.run.ended = rig.n;
    p.protocolStatus(&rig.run);
    try rig.press(&p.run_box);
    try testing.expect(p.takeProtocol().? == .run and !p.killed);
}

fn stepsFrame(w: *std.Io.Writer, rig: *TestRig, name: []const u8) !void {
    return stepsFrameAt(w, rig, name, .{ 400, 400 });
}

fn stepsFrameAt(w: *std.Io.Writer, rig: *TestRig, name: []const u8, mouse: [2]f32) !void {
    var batch: font.Batch = .{ .font = &rig.face, .vertices = rig.vertices };
    rig.patch.mouse = mouse;
    rig.patch.draw(&batch, 1400, 870, &rig.notes, rig.n);
    rig.patch.drawStop(&batch, 1400);
    try testing.expect(batch.len + 6 <= rig.vertices.len);
    try w.print("frame {s} 1400 870\n", .{name});
    try writeQuadLines(w, rig.vertices[0..batch.len]);
}

test "frames of the sweeps' screen, written out when DIMNA_PATCH_STEPS_OUT names a file: a run under way, one over with a middle sweep bright, and one refused by the limit" {
    const path = std.c.getenv("DIMNA_PATCH_STEPS_OUT") orelse return;
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    {
        var rig: TestRig = undefined;
        try rig.init();
        defer rig.deinit();
        rig.cell = .{ .rm = 503, .ra = 10, .noise = 1.2 };
        // As many quads as the window itself has room for.
        testing.allocator.free(rig.vertices);
        rig.vertices = try testing.allocator.alloc(font.Vertex, display_mod.patch_text_vertices);
        try rig.useProtocols(&.{ .{ "iv-steps.toml", protocol.example }, .{ "too-far.toml", far_protocol } });
        const p = &rig.patch;
        p.setStage(.whole_cell);
        _ = p.takeNote();
        p.rec.state = .recording;
        rig.feed(0.5);
        p.runProtocol();
        rig.takeProtocol();
        rig.feed(0.1 + 6 * 0.5 + 0.08);
        try stepsFrame(&out.writer, &rig, "running");
        rig.feed(3.0);
        for (0..5) |_| p.stepHighlight(-1);
        try stepsFrame(&out.writer, &rig, "finished");
        p.chooseProtocol(1);
        p.runProtocol();
        try stepsFrame(&out.writer, &rig, "refused");
    }
    const file = try std.Io.Dir.cwd().createFile(testing.io, std.mem.span(path), .{});
    defer file.close(testing.io);
    try file.writeStreamingAll(testing.io, out.written());
}

// ---- The sweeps' time (timezoom.zig) ----

/// A finished family of the example protocol (11 sweeps of 4000 samples: 400 before the
/// step, 2000 of step, 1600 after) on a cell, with the sweeps' screen drawn at 1400 by
/// 870: its panels are 924 pixels wide from the left, so a pixel is 4000/924 samples.
const ZoomRig = struct {
    rig: TestRig = undefined,

    fn init(self: *ZoomRig, cell: Cell, finish: bool) !void {
        try self.rig.init();
        self.rig.cell = cell;
        testing.allocator.free(self.rig.vertices);
        self.rig.vertices = try testing.allocator.alloc(font.Vertex, display_mod.patch_text_vertices);
        try self.rig.useProtocols(&.{ .{ "iv-steps.toml", protocol.example }, .{ "slow.toml", "name = \"slow\"\nkind = \"steps\"\nfirst_mv = -4\nstep_mv = 4\ncount = 3\npre_ms = 20\nstep_ms = 200\npost_ms = 80\ninterval_ms = 500\n" } });
        self.rig.feed(0.5);
        self.rig.patch.runProtocol();
        self.rig.takeProtocol();
        if (finish) {
            self.rig.feed(6.0);
            try testing.expectEqual(protocol.State.completed, self.rig.patch.proto.state);
        }
        try self.frame();
    }

    fn frame(self: *ZoomRig) !void {
        testing.allocator.free(try self.rig.draw());
    }

    /// The pointer there with the left button as given (`pressed`: it went down now),
    /// and a frame.
    fn pointer(self: *ZoomRig, x: f32, y: f32, down: bool, pressed: bool) ![]u8 {
        var in: Input = .{ .left_down = down };
        if (pressed) in.clicks = 1;
        self.rig.patch.input(&in, x, y);
        return self.rig.draw();
    }

    fn drag(self: *ZoomRig, from: f32, to: f32, y: f32) !void {
        testing.allocator.free(try self.pointer(from, y, true, true));
        testing.allocator.free(try self.pointer(to, y, true, false));
        testing.allocator.free(try self.pointer(to, y, false, false));
    }

    fn wheel(self: *ZoomRig, in_given: Input, x: f32, y: f32) !void {
        self.rig.patch.input(&in_given, x, y);
        try self.frame();
    }

    fn shown(self: *const ZoomRig) [2]f64 {
        return self.rig.patch.time.shown(self.rig.patch.family.?.t.sweep());
    }

    /// The dots of the last frame: squares of 5 pixels in the first trace's colour.
    fn dots(self: *const ZoomRig) usize {
        var n: usize = 0;
        const colour = traceColour(0);
        for (0..self.rig.quads) |q| {
            const v = self.rig.vertices[q * 6 ..][0..6];
            if (!std.mem.eql(u8, v[0].colour[0..3], colour[0..3]) or v[0].uv[0] * font.atlas_size >= 8) continue;
            var lo = v[0].pos;
            var hi = v[0].pos;
            for (v) |p| {
                lo = .{ @min(lo[0], p.pos[0]), @min(lo[1], p.pos[1]) };
                hi = .{ @max(hi[0], p.pos[0]), @max(hi[1], p.pos[1]) };
            }
            if (hi[0] - lo[0] == 5 and hi[1] - lo[1] == 5) n += 1;
        }
        return n;
    }
};

test "a drag across the sweeps marks a time and shows it: the span is the pixels' samples, in either panel; a short drag is a click" {
    var z: ZoomRig = .{};
    try z.init(.{ .rm = 500 }, true);
    defer z.rig.deinit();
    const p = &z.rig.patch;
    const cur = p.steps_boxes[0];
    const cmd = p.steps_boxes[1];
    try testing.expectEqual(Box{ 0, cur[1], 924, cur[3] }, cur);
    try testing.expect(!p.time.zoomed());
    var text = try z.rig.draw();
    try TestRig.expectHas(text, "-20 ms");
    try TestRig.expectHas(text, "+180 ms");
    try testing.expect(!TestRig.says(text, "ms shown"));
    testing.allocator.free(text);

    // Down at pixel 231 (sample 1000, 30 ms after the step's start), held to pixel 462
    // (sample 2000, 80 ms): the wash says so, and nothing is zoomed until it is let go.
    const y = cur[1] + 200;
    testing.allocator.free(try z.pointer(231, y, true, true));
    text = try z.pointer(462, y, true, false);
    try TestRig.expectHas(text, "30.0 to 80.0 ms: 50.0 ms");
    try testing.expect(!p.time.zoomed());
    testing.allocator.free(text);
    text = try z.pointer(462, y, false, false);
    try testing.expectEqual([2]f64{ 1000, 2000 }, z.shown());
    try TestRig.expectSays(text, "50.0 ms shown, from 30.0");
    try testing.expect(!TestRig.says(text, " to 80.0 ms:"));
    // The ticks: every 10 ms from the step's start, which is not in view.
    try TestRig.expectHas(text, "30");
    try TestRig.expectHas(text, "70");
    try testing.expect(!TestRig.has(text, "-20 ms") and !TestRig.has(text, "+180 ms"));
    // The bright sweep's label and the count are as they were.
    try TestRig.expectSays(text, "sweep 11: +10 mV, 20.");
    try TestRig.expectHas(text, "11 of 11 sweeps");
    testing.allocator.free(text);

    // A second drag, in the command's panel and from right to left, within what is
    // shown: 1000 samples across 924 pixels now.
    try z.drag(693, 462, cmd[1] + 40);
    try testing.expectEqual([2]f64{ 1500, 1750 }, z.shown());
    // Three pixels: not a zoom. And a press that is let go where it went down.
    try z.drag(300, 303, y);
    try z.drag(500, 500, y);
    try testing.expectEqual([2]f64{ 1500, 1750 }, z.shown());
    // A drag that begins on the Cell column is not the panels'.
    try z.drag(1000, 1200, y);
    try testing.expectEqual([2]f64{ 1500, 1750 }, z.shown());
    // One that ends beyond the panel's side: to the side.
    try z.drag(462, 1300, y);
    try testing.expectEqual([2]f64{ 1625, 1750 }, z.shown());
    // Nothing of this was asked of the 1401.
    try testing.expect(p.takeRequest() == null and p.takeProtocol() == null);
}

test "the wheel on the sweeps: plain is the current's scale as ever; Alt is the time about the pointer; sideways and Ctrl+Shift move along" {
    var z: ZoomRig = .{};
    try z.init(.{ .rm = 500 }, true);
    defer z.rig.deinit();
    const p = &z.rig.patch;
    const cur = p.steps_boxes[0];
    const y = cur[1] + 200;
    // Plain: the scale, not the time.
    const scale0 = p.stepsScale().step;
    try z.wheel(.{ .scroll_y = -15 }, 231, y);
    try testing.expectEqual(scale0 - 1, p.stepsScale().step);
    try testing.expect(!p.time.zoomed());
    // Alt, towards (negative, as it makes the time base shorter elsewhere): two thirds
    // as much time a click, the sample under the pointer (1000) staying under it; the
    // scale is left alone.
    try z.wheel(.{ .scroll_y = -15, .alt = true }, 231, y);
    try testing.expectEqual(scale0 - 1, p.stepsScale().step);
    var s = z.shown();
    try testing.expectApproxEqAbs(4000.0 / 1.5, s[1] - s[0], 1e-6);
    try testing.expectApproxEqAbs(1000, p.time.sampleAt(0.25, 4000), 1e-6);
    for (0..5) |_| try z.wheel(.{ .scroll_y = -15, .alt = true }, 231, y);
    s = z.shown();
    try testing.expectApproxEqAbs(4000.0 / std.math.pow(f64, 1.5, 6), s[1] - s[0], 1e-6);
    try testing.expectApproxEqAbs(1000, p.time.sampleAt(0.25, 4000), 1e-6);
    // Over the command's panel too, and with a sideways wheel under Alt.
    try z.wheel(.{ .scroll_x = 15, .alt = true }, 231, p.steps_boxes[1][1] + 30);
    s = z.shown();
    try testing.expectApproxEqAbs(4000.0 / std.math.pow(f64, 1.5, 5), s[1] - s[0], 1e-6);
    // Along: a tenth of what is shown a click, sideways or with Ctrl+Shift; the width
    // stays, and so does the scale.
    const width = s[1] - s[0];
    try z.wheel(.{ .scroll_x = 15 }, 231, y);
    try testing.expectApproxEqAbs(s[0] + width / 10, z.shown()[0], 1e-6);
    try z.wheel(.{ .scroll_y = -30, .ctrl = true, .shift = true }, 231, y);
    try testing.expectApproxEqAbs(s[0] - width / 10, z.shown()[0], 1e-6);
    try testing.expectApproxEqAbs(width, z.shown()[1] - z.shown()[0], 1e-6);
    try testing.expectEqual(scale0 - 1, p.stepsScale().step);
    // Over the Cell column the time is left alone.
    const before = z.shown();
    try z.wheel(.{ .scroll_y = -15, .alt = true }, 1100, y);
    try testing.expectEqual(before, z.shown());
    // Away, until it is the whole sweep again: no longer zoomed.
    for (0..8) |_| try z.wheel(.{ .scroll_y = 15, .alt = true }, 231, y);
    try testing.expect(!p.time.zoomed());
    // On the test pulse's screen none of it does anything to the time.
    p.setView(.sealing);
    try z.wheel(.{ .scroll_y = -15, .alt = true }, 231, y);
    try testing.expect(!p.time.zoomed());
}

test "whole, onset and offset: the buttons of the Protocol section and the keys w, o, t and Backspace; the ticks are in ms from the step's start" {
    var z: ZoomRig = .{};
    try z.init(.{ .rm = 500 }, true);
    defer z.rig.deinit();
    const p = &z.rig.patch;
    try testing.expectEqual(Patch.TimePart.whole, p.timeShown().?);
    // Onset: from 2 ms (40 samples) before the step's start to 20 ms (400) after.
    try z.rig.press(&p.time_boxes[1]);
    try testing.expectEqual([2]f64{ 360, 800 }, z.shown());
    try testing.expectEqual(Patch.TimePart.onset, p.timeShown().?);
    var text = try z.rig.draw();
    try TestRig.expectSays(text, "22.0 ms shown, from -2.0");
    // Ticks every 5 ms: 0 is the step's start.
    for ([_][]const u8{ "0", "5", "10", "15" }) |tick| try TestRig.expectHas(text, tick);
    try TestRig.expectSays(text, "sweep 11: +10 mV, 20.");
    testing.allocator.free(text);
    // Offset: the same about the step's end (100 ms after its start).
    try z.rig.press(&p.time_boxes[2]);
    try testing.expectEqual([2]f64{ 2360, 2800 }, z.shown());
    try testing.expectEqual(Patch.TimePart.offset, p.timeShown().?);
    text = try z.rig.draw();
    try TestRig.expectSays(text, "22.0 ms shown, from 98.0");
    for ([_][]const u8{ "100", "105", "110", "115" }) |tick| try TestRig.expectHas(text, tick);
    testing.allocator.free(text);
    // Again: as it is.
    try z.rig.press(&p.time_boxes[2]);
    try testing.expectEqual([2]f64{ 2360, 2800 }, z.shown());
    try z.rig.press(&p.time_boxes[0]);
    try testing.expect(!p.time.zoomed());

    // The keys, with the pointer anywhere (here over the Cell column).
    const x = p.cell_box[0] + 40;
    const y = p.cell_box[1] + 300;
    z.rig.keyAt('o', x, y);
    try testing.expectEqual([2]f64{ 360, 800 }, z.shown());
    z.rig.keyAt('t', x, y);
    try testing.expectEqual([2]f64{ 2360, 2800 }, z.shown());
    z.rig.keyAt('w', x, y);
    try testing.expect(!p.time.zoomed());
    z.rig.keyAt('o', x, y);
    var in: Input = .{};
    in.keys[0] = .{ .named = .backspace };
    in.num_keys = 1;
    p.input(&in, x, y);
    try testing.expect(!p.time.zoomed());
    // , and . choose the bright sweep while close, and its label follows.
    z.rig.keyAt('o', x, y);
    for (0..4) |_| z.rig.keyAt(',', x, y);
    text = try z.rig.draw();
    try TestRig.expectSays(text, "sweep 7: +2 mV, 4.");
    try testing.expectEqual([2]f64{ 360, 800 }, z.shown());
    testing.allocator.free(text);
    // Deep: a quarter of a ms needs decimals on its ticks.
    p.time.set(398, 403, 4000);
    text = try z.rig.draw();
    try TestRig.expectSays(text, "0.250 ms shown, from -0.100");
    for ([_][]const u8{ "-0.10", "-0.05", "0.00", "0.05", "0.10" }) |tick| try TestRig.expectHas(text, tick);
    testing.allocator.free(text);
    // On the test pulse's screen the keys are not the time's, and there are no buttons.
    p.time.whole();
    p.setView(.sealing);
    try z.frame();
    z.rig.keyAt('o', x, y);
    try testing.expect(!p.time.zoomed());
    try testing.expectEqual(Box{ 0, 0, 0, 0 }, p.time_boxes[1]);
    try testing.expect(p.takeRequest() == null and p.takeProtocol() == null);
}

test "what is measured does not change with the time shown: every sweep's steady current and the family's slope, zoomed before, during or after the run" {
    const cell: Cell = .{ .ra = 10, .rm = 503, .cm = 33, .noise = 1.2 };
    // One family never zoomed, to compare with.
    var plain: ZoomRig = .{};
    try plain.init(cell, true);
    defer plain.rig.deinit();
    const want = try plain.rig.draw();
    defer testing.allocator.free(want);
    const slope_at = std.mem.indexOf(u8, want, "slope of the family").?;
    const slope = want[slope_at..std.mem.indexOfScalarPos(u8, want, slope_at, '\n').?];
    const fit_at = std.mem.indexOf(u8, want, "(11 sweeps, ").?;
    const fit = want[fit_at..std.mem.indexOfScalarPos(u8, want, fit_at, '\n').?];

    // The same family, with the time changed all the while: on the onset before a
    // sweep is over, dragged in mid-run, on the tails at the end.
    var z: ZoomRig = .{};
    try z.init(cell, false);
    defer z.rig.deinit();
    const p = &z.rig.patch;
    p.showTime(.onset);
    z.rig.feed(0.1 + 3 * 0.5 + 0.07);
    try z.frame();
    try z.drag(100, 300, p.steps_boxes[0][1] + 100);
    z.rig.feed(2.0);
    try z.wheel(.{ .scroll_y = -45, .alt = true }, 500, p.steps_boxes[0][1] + 100);
    // And the current's scale: the wheel, a move, a fit.
    try z.wheel(.{ .scroll_y = -15 }, 500, p.steps_boxes[0][1] + 100);
    p.panY(3);
    p.fitY();
    z.rig.feed(2.5);
    try testing.expectEqual(protocol.State.completed, p.proto.state);
    p.showTime(.offset);
    const got = try z.rig.draw();
    defer testing.allocator.free(got);
    try TestRig.expectSays(got, slope);
    try TestRig.expectSays(got, fit);
    const a = &plain.rig.patch.family.?;
    const b = &p.family.?;
    try testing.expectEqual(11, b.measuredCount());
    for (a.sweeps, b.sweeps) |x, y| {
        try testing.expect(x.measured and y.measured);
        try testing.expectEqual(x.steady_pa, y.steady_pa);
        try testing.expectEqual(x.level_mv, y.level_mv);
    }
    // And every sample kept is the same: the time shown is of the display only.
    try testing.expectEqualSlices(i16, a.cur, b.cur);
    try testing.expectEqualSlices(i16, a.cmd, b.cmd);
    // After the run: the label's current and the slope stay through every change.
    for ([_]Patch.TimePart{ .onset, .whole, .offset }) |part| {
        p.showTime(part);
        p.fitY();
        p.zoomY(-2, 0.3);
        const text = try z.rig.draw();
        defer testing.allocator.free(text);
        try TestRig.expectSays(text, slope);
        try TestRig.expectSays(text, fit);
        try TestRig.expectHas(text, "sweep 11: +10 mV, 19.5 pA");
    }
}

test "close up every sample of the family is drawn: joined by straight lines once there are fewer than pixels, each with its dot from 6 pixels apart; the charging current is all there" {
    var z: ZoomRig = .{};
    // 10 megohms of access into 33 pF: 0.32 ms, some 6 samples.
    try z.init(.{ .ra = 10, .rm = 503, .cm = 33 }, true);
    defer z.rig.deinit();
    const p = &z.rig.patch;
    // The whole sweep: 4000 samples in 924 pixels are columns, not points.
    try testing.expect(!p.drawn.joined and !p.drawn.dots);
    try testing.expectEqual(0, p.drawn.from);
    try testing.expectEqual(3999, p.drawn.to);
    try testing.expectEqual(0, z.dots());
    // The onset: 440 samples, 2.1 pixels apart: every one a point, joined; no dots yet.
    p.showTime(.onset);
    try z.frame();
    try testing.expect(p.drawn.joined and !p.drawn.dots);
    try testing.expectEqual(360, p.drawn.from);
    try testing.expectEqual(800, p.drawn.to);
    try testing.expectApproxEqAbs(2.1, p.drawn.px_per_sample, 0.001);
    try testing.expectEqual(0, z.dots());
    // 100 samples (5 ms): 9.24 pixels apart, each with its dot. (The scale is as it
    // was: every sample of every sweep fits in it, the charging currents too.)
    p.time.set(380, 480, 4000);
    try z.frame();
    try testing.expect(p.drawn.joined and p.drawn.dots);
    try testing.expectEqual(380, p.drawn.from);
    try testing.expectEqual(480, p.drawn.to);
    try testing.expectApproxEqAbs(9.24, p.drawn.px_per_sample, 0.001);
    // A dot for each sample of the bright sweep in view, the sides' included.
    try testing.expectEqual(101, z.dots());
    // What is drawn is what was sampled, at every sample: the bright sweep (+10 mV) has
    // its peak on the sample after the step's start (the ADC reads the DAC one late)
    // and falls by e in 0.32 ms: 980 pA of charging current on 19.5 of steady.
    const fam = &p.family.?;
    const cur = fam.current(10);
    const pa = p.o.pa_per_count;
    try testing.expectApproxEqAbs(0, @as(f64, @floatFromInt(cur[400])) * pa, 0.5);
    try testing.expectApproxEqAbs(1000, @as(f64, @floatFromInt(cur[401])) * pa, 1);
    const tau = 33e-12 * (10.0 * 503.0 / 513.0) * 1e6;
    for (1..30) |k| {
        const want = 19.493 + 980.507 * @exp(-@as(f64, @floatFromInt(k - 1)) / 20_000 / tau);
        try testing.expectApproxEqAbs(want, @as(f64, @floatFromInt(cur[400 + k])) * pa, 0.5);
    }
    // And the other way after the step's end: the tail.
    try testing.expectApproxEqAbs(-980.5, @as(f64, @floatFromInt(cur[2401])) * pa, 1);
    // Very close: 8 samples, 115 pixels apart; nine dots, with the sides'.
    p.time.set(398, 406, 4000);
    try z.frame();
    try testing.expectEqual(398, p.drawn.from);
    try testing.expectEqual(406, p.drawn.to);
    try testing.expectEqual(9, z.dots());
    // No closer than four samples, however far the wheel is turned.
    for (0..30) |_| try z.wheel(.{ .scroll_y = -15, .alt = true }, 462, p.steps_boxes[0][1] + 100);
    try testing.expectEqual(4, z.shown()[1] - z.shown()[0]);
}

test "the time while a family runs: the part chosen stays as sweeps come in, a sweep under way is drawn as far as it has come, and the next run of the same times keeps it" {
    var z: ZoomRig = .{};
    try z.init(.{ .ra = 10, .rm = 503, .cm = 33 }, false);
    defer z.rig.deinit();
    const p = &z.rig.patch;
    // Into the fourth sweep's step, 70 ms after its start; the onset.
    z.rig.feed(0.1 + 3 * 0.5 + 0.02 + 0.005);
    try z.rig.press(&p.time_boxes[1]);
    try testing.expect(p.protocolRunning());
    try testing.expectEqual([2]f64{ 360, 800 }, z.shown());
    var text = try z.rig.draw();
    try TestRig.expectHas(text, "4 of 11 sweeps");
    try TestRig.expectHas(text, "sweep 4: -4 mV");
    try TestRig.expectSays(text, "22.0 ms shown, from -2.0");
    testing.allocator.free(text);
    // The fourth has come 5 ms into its step: drawn from the left to there.
    try testing.expectEqual(360, p.drawn.from);
    try testing.expect(p.drawn.to >= 495 and p.drawn.to <= 505);
    // More sweeps: the time stays, the newest is the bright one.
    z.rig.feed(1.2);
    text = try z.rig.draw();
    try TestRig.expectHas(text, "6 of 11 sweeps");
    try testing.expectEqual([2]f64{ 360, 800 }, z.shown());
    try testing.expectEqual(800, p.drawn.to);
    testing.allocator.free(text);
    // A drag while it runs.
    try z.drag(0, 462, p.steps_boxes[0][1] + 100);
    try testing.expectEqual([2]f64{ 360, 580 }, z.shown());
    try testing.expect(p.protocolRunning());
    z.rig.feed(4.0);
    try testing.expectEqual(protocol.State.completed, p.proto.state);
    try testing.expectEqual(11, p.family.?.measuredCount());
    // The same protocol again: the same part of it is shown from the first sweep.
    p.runProtocol();
    z.rig.takeProtocol();
    z.rig.feed(0.3);
    try z.frame();
    try testing.expectEqual([2]f64{ 360, 580 }, z.shown());
    z.rig.feed(6.0);
    // Another protocol, of other times: the whole of it.
    p.chooseProtocol(1);
    p.runProtocol();
    z.rig.takeProtocol();
    z.rig.feed(0.3);
    try z.frame();
    try testing.expect(!p.time.zoomed());
}

test "frames of the sweeps' time, written out when DIMNA_PATCH_ZOOM_OUT names a file: the whole family, a drag, the onset, the offset, and close enough for dots" {
    const path = std.c.getenv("DIMNA_PATCH_ZOOM_OUT") orelse return;
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var z: ZoomRig = .{};
    try z.init(.{ .ra = 10, .rm = 503, .cm = 33, .noise = 1.2 }, true);
    defer z.rig.deinit();
    const p = &z.rig.patch;
    p.rec.state = .recording;
    for (0..3) |_| p.stepHighlight(-1);
    try stepsFrame(&out.writer, &z.rig, "1-whole");
    // A drag from 15 ms before the step's start to 25 ms after it, still held.
    const y = p.steps_boxes[0][1] + 260;
    testing.allocator.free(try z.pointer(23, y, true, true));
    var in: Input = .{ .left_down = true };
    p.input(&in, 208, y);
    try stepsFrameAt(&out.writer, &z.rig, "2-drag", .{ 208, y });
    in = .{};
    p.input(&in, 208, y);
    try z.frame();
    // The onset: the charging currents.
    p.showTime(.onset);
    try stepsFrame(&out.writer, &z.rig, "3-onset");
    p.showTime(.offset);
    try stepsFrame(&out.writer, &z.rig, "4-offset");
    // 2 ms about the step's start: 40 samples, 23 pixels apart.
    p.time.set(390, 430, 4000);
    try stepsFrame(&out.writer, &z.rig, "5-dots");
    // A tail close up in time and in pA: 5 ms from the step's end, the scale fitted to
    // what is shown of the bright sweep, then two steps closer about the baseline.
    p.time.set(2395, 2500, 4000);
    p.fitY();
    try stepsFrame(&out.writer, &z.rig, "7-tail-fitted");
    // As the wheel at the baseline's height would leave it: 12.5 pA a division about 0.
    p.steps_y = .{ .centre = 0, .step = 5 };
    try stepsFrame(&out.writer, &z.rig, "8-tail-closer");
    p.steps_y = null;
    // And a run under way, on its onset: the fifth sweep 6 ms into its step.
    p.runProtocol();
    z.rig.takeProtocol();
    z.rig.feed(0.1 + 4 * 0.5 + 0.02 + 0.006);
    p.showTime(.onset);
    try stepsFrame(&out.writer, &z.rig, "6-running");
    const file = try std.Io.Dir.cwd().createFile(testing.io, std.mem.span(path), .{});
    defer file.close(testing.io);
    try file.writeStreamingAll(testing.io, out.written());
}

test "the sweeps' current scale: the wheel is about the pointer's height, a grab moves time and pA together, the arrows move a division, fit is once and on request, and whole leaves it alone" {
    var z: ZoomRig = .{};
    try z.init(.{ .ra = 10, .rm = 503, .cm = 33 }, true);
    defer z.rig.deinit();
    const p = &z.rig.patch;
    const cur = p.steps_boxes[0];
    const cmd = p.steps_boxes[1];
    // At first: every sample of every sweep fits (charging currents of 1000 pA either
    // way), about 0: 2000 pA from the middle to the top, 500 pA a division.
    try testing.expectEqual(null, p.steps_y);
    try testing.expectEqual(Patch.StepsY{ .centre = 0, .step = 10 }, p.stepsScale());
    var text = try z.rig.draw();
    try TestRig.expectHas(text, "500 pA/div");
    // Labelled at round values, every other division.
    for ([_][]const u8{ "1000 pA", "0 pA", "-1000 pA" }) |label| try TestRig.expectHas(text, label);
    testing.allocator.free(text);
    const top = p.steps_plot.top;
    const height = p.steps_plot.bottom - top;

    // The wheel a quarter of the way down the plot, where 1000 pA is: a step closer
    // (1000 pA from the middle to the top) and 1000 pA still a quarter of the way down.
    const y_quarter = top + height / 4;
    try z.wheel(.{ .scroll_y = -15 }, 300, y_quarter);
    try testing.expectEqual(Patch.StepsY{ .centre = 500, .step = 9 }, p.steps_y.?);
    try z.wheel(.{ .scroll_y = -15 }, 300, y_quarter);
    try testing.expectEqual(Patch.StepsY{ .centre = 750, .step = 8 }, p.steps_y.?);
    text = try z.rig.draw();
    try TestRig.expectHas(text, "125 pA/div");
    for ([_][]const u8{ "1200 pA", "800 pA", "400 pA" }) |label| try TestRig.expectHas(text, label);
    testing.allocator.free(text);
    // And away again: as it was, but now the owner's (it no longer fits itself).
    try z.wheel(.{ .scroll_y = 30 }, 300, y_quarter);
    try z.wheel(.{ .scroll_y = 30 }, 300, y_quarter);
    try testing.expectEqual(Patch.StepsY{ .centre = 0, .step = 10 }, p.steps_y.?);
    // Over the command's panel the wheel is nothing's.
    try z.wheel(.{ .scroll_y = -15 }, 300, cmd[1] + 40);
    try testing.expectEqual(Patch.StepsY{ .centre = 0, .step = 10 }, p.steps_y.?);
    // No time was changed by any of it.
    try testing.expect(!p.time.zoomed());

    // The arrows: a division up or down; left and right a tenth of the time shown.
    var in: Input = .{};
    in.keys[0] = .{ .named = .up };
    in.num_keys = 1;
    p.input(&in, 300, y_quarter);
    try testing.expectEqual(500, p.steps_y.?.centre);
    in.keys[0] = .{ .named = .down };
    p.input(&in, 300, y_quarter);
    p.input(&in, 300, y_quarter);
    try testing.expectEqual(-500, p.steps_y.?.centre);
    p.showTime(.onset);
    in.keys[0] = .{ .named = .right };
    p.input(&in, 300, y_quarter);
    try testing.expectEqual([2]f64{ 404, 844 }, z.shown());
    in.keys[0] = .{ .named = .left };
    p.input(&in, 300, y_quarter);
    try testing.expectEqual([2]f64{ 360, 800 }, z.shown());

    // A grab with the middle button: 210 pixels to the right is 100 samples earlier
    // (2.1 pixels a sample), and an eighth of the plot's height down is a division
    // more at the middle. What was under the pointer is still under it.
    p.steps_y = .{ .centre = 0, .step = 10 };
    in = .{ .middle_down = true, .middle_clicks = 1 };
    p.input(&in, 400, y_quarter);
    try z.frame();
    in = .{ .middle_down = true };
    p.input(&in, 610, y_quarter + height / 8);
    try z.frame();
    try testing.expectApproxEqAbs(260, z.shown()[0], 1e-3);
    try testing.expectApproxEqAbs(700, z.shown()[1], 1e-3);
    try testing.expectApproxEqAbs(500, p.steps_y.?.centre, 1e-3);
    // Held still: nothing more. Let go: the next move of the pointer moves nothing.
    try z.frame();
    in = .{};
    p.input(&in, 610, y_quarter + height / 8);
    try z.frame();
    p.input(&in, 300, y_quarter);
    try z.frame();
    try testing.expectApproxEqAbs(260, z.shown()[0], 1e-3);
    try testing.expectApproxEqAbs(500, p.steps_y.?.centre, 1e-3);
    // Shift and the left button are the same, and mark no time.
    in = .{ .left_down = true, .clicks = 1, .shift = true };
    p.input(&in, 610, y_quarter);
    try z.frame();
    in = .{ .left_down = true, .shift = true };
    p.input(&in, 400, y_quarter - height / 8);
    text = try z.rig.draw();
    try testing.expect(!TestRig.says(text, " ms: "));
    testing.allocator.free(text);
    in = .{};
    p.input(&in, 400, y_quarter - height / 8);
    try z.frame();
    try testing.expectApproxEqAbs(360, z.shown()[0], 1e-3);
    try testing.expectApproxEqAbs(800, z.shown()[1], 1e-3);
    try testing.expectApproxEqAbs(0, p.steps_y.?.centre, 1e-3);
    // Over the command's panel a grab moves the time only.
    in = .{ .middle_down = true, .middle_clicks = 1 };
    p.input(&in, 400, cmd[1] + 40);
    try z.frame();
    in = .{ .middle_down = true };
    p.input(&in, 505, cmd[1] + 80);
    try z.frame();
    in = .{};
    p.input(&in, 505, cmd[1] + 80);
    try z.frame();
    try testing.expectApproxEqAbs(310, z.shown()[0], 1e-3);
    try testing.expectApproxEqAbs(0, p.steps_y.?.centre, 1e-3);

    // The tails: fit, once, to what is shown of the bright sweep (+10 mV: -980 pA
    // falling back to 0): 1000 pA from top to bottom about -490.
    p.showTime(.offset);
    try z.rig.press(&p.y_boxes[1]);
    try testing.expectEqual(1000, stepValue(p.steps_y.?.step));
    try testing.expectEqual(-500, p.steps_y.?.centre);
    const at_tails = p.steps_y.?;
    // Another sweep made the bright one, another time shown: the scale stays (nothing
    // fits itself); f fits again.
    for (0..3) |_| z.rig.keyAt(',', cur[0] + 50, cur[1] + 50);
    p.showTime(.onset);
    try z.frame();
    try testing.expectEqual(at_tails, p.steps_y.?);
    z.rig.keyAt('f', cur[0] + 50, cur[1] + 50);
    try testing.expect(!std.meta.eql(at_tails, p.steps_y.?));
    // whole (and w, and Backspace) is the time's alone.
    const mine = p.steps_y.?;
    try z.rig.press(&p.time_boxes[0]);
    try testing.expect(!p.time.zoomed());
    try testing.expectEqual(mine, p.steps_y.?);
    p.showTime(.offset);
    z.rig.keyAt('w', cur[0] + 50, cur[1] + 50);
    try testing.expectEqual(mine, p.steps_y.?);
    // all (and a): every sample of every sweep again, and the time is left alone.
    p.showTime(.offset);
    try z.rig.press(&p.y_boxes[0]);
    try testing.expectEqual(null, p.steps_y);
    try testing.expectEqual(Patch.TimePart.offset, p.timeShown().?);
    p.fitY();
    z.rig.keyAt('a', cur[0] + 50, cur[1] + 50);
    try testing.expectEqual(null, p.steps_y);
    // The same protocol run again keeps the owner's scale; nothing was asked of the 1401
    // by any of this but that run.
    p.zoomY(-2, 0.5);
    const kept = p.steps_y.?;
    try testing.expect(p.takeRequest() == null and p.takeProtocol() == null);
    p.runProtocol();
    z.rig.takeProtocol();
    z.rig.feed(0.3);
    try z.frame();
    try testing.expectEqual(kept, p.steps_y.?);
}

test "currents from the ADC's limit down to a few pA: charging currents of 10 nA that clip, steady currents of 200 pA, and the scale goes from one to the other and beyond" {
    var z: ZoomRig = .{};
    // 1 megohm of access into 50 megohms: 10 nA at the step's start for 10 mV (which
    // is the ADC's limit at 2000 pA/V), 196 pA steady.
    try z.init(.{ .ra = 1, .rm = 50, .cm = 33, .noise = 0.5 }, true);
    defer z.rig.deinit();
    const p = &z.rig.patch;
    const fam = &p.family.?;
    try testing.expectEqual(32767, fam.cur_max);
    try testing.expectEqual(-32768, fam.cur_min);
    // At first all of it fits: 5 nA a division, and the labels say so.
    var text = try z.rig.draw();
    try TestRig.expectHas(text, "5000 pA/div");
    for ([_][]const u8{ "10000 pA", "0 pA", "-10000 pA" }) |label| try TestRig.expectHas(text, label);
    try TestRig.expectHas(text, "sweep 11: +10 mV, 196.1 pA");
    testing.allocator.free(text);
    // The steady part of the bright sweep, fitted: its noise fills the plot, 10,000
    // times closer, and the labels have the decimal that needs.
    p.time.set(1400, 2300, 4000);
    p.fitY();
    try testing.expectEqual(2, stepValue(p.steps_y.?.step));
    try testing.expectEqual(196, p.steps_y.?.centre);
    text = try z.rig.draw();
    try TestRig.expectHas(text, "0.5 pA/div");
    try TestRig.expectHas(text, "sweep 11: +10 mV, 196.1 pA");
    var labels: usize = 0;
    var at: usize = 0;
    while (std.mem.indexOfPos(u8, text, at, " \"19")) |i| : (at = i + 1) {
        const end = std.mem.indexOfScalarPos(u8, text, i + 2, '"').?;
        const label = text[i + 2 .. end];
        if (!std.mem.endsWith(u8, label, " pA")) continue;
        const value = try std.fmt.parseFloat(f64, label[0 .. label.len - 3]);
        try testing.expectApproxEqAbs(196, value, 2);
        try testing.expectEqual(label.len - 5, std.mem.indexOfScalar(u8, label, '.').?);
        labels += 1;
    }
    try testing.expectEqual(4, labels);
    testing.allocator.free(text);
    // The wheel from there: as close as 1 pA from the middle to the top, as wide as
    // 1 uA, and no further either way; the value under the pointer stays put.
    const mid = (p.steps_plot.top + p.steps_plot.bottom) / 2;
    const centre = p.steps_y.?.centre;
    for (0..30) |_| try z.wheel(.{ .scroll_y = -15 }, 300, mid);
    try testing.expectEqual(Patch.y_step_least, p.steps_y.?.step);
    try testing.expectApproxEqAbs(centre, p.steps_y.?.centre, 1e-9);
    text = try z.rig.draw();
    try TestRig.expectHas(text, "0.25 pA/div");
    testing.allocator.free(text);
    for (0..40) |_| try z.wheel(.{ .scroll_y = 15 }, 300, mid);
    try testing.expectEqual(Patch.y_step_most, p.steps_y.?.step);
    try testing.expectApproxEqAbs(centre, p.steps_y.?.centre, 1e-9);
    // Back to where all of it fits in 14 clicks' worth: 20 nA from the middle to the top.
    p.steps_y = null;
    try testing.expectEqual(20000, stepValue(p.stepsScale().step));
    // A scale moved wholly above or below what is drawn shows nothing wrong: the
    // traces are held at the plot's edge, not drawn outside it.
    p.steps_y = .{ .centre = 50_000, .step = 6 };
    try z.frame();
}

fn frameSized(w: *std.Io.Writer, rig: *TestRig, name: []const u8, width: u32, height: u32) !void {
    var batch: font.Batch = .{ .font = &rig.face, .vertices = rig.vertices };
    rig.patch.mouse = .{ 400, 400 };
    rig.patch.draw(&batch, width, height, &rig.notes, rig.n);
    rig.patch.drawStop(&batch, width);
    try testing.expect(batch.len + 6 <= rig.vertices.len);
    try w.print("frame {s} {d} {d}\n", .{ name, width, height });
    try writeQuadLines(w, rig.vertices[0..batch.len]);
}

/// Types `string` into the value being typed, and Enter.
fn typeValue(p: *Patch, string: []const u8) void {
    var in: Input = .{};
    @memcpy(in.text[0..string.len], string);
    in.text_len = string.len;
    in.keys[0] = .{ .named = .enter };
    in.num_keys = 1;
    p.takeEntryKeys(&in);
}

test "frames of the Protocol section's values, written out when DIMNA_PATCH_EDIT_OUT names a file: as the file has them, changed, refused by the limit, refused for a step too long, and both window sizes" {
    const path = std.c.getenv("DIMNA_PATCH_EDIT_OUT") orelse return;
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var z: ZoomRig = .{};
    try z.init(.{ .ra = 10, .rm = 503, .cm = 33, .noise = 1.2 }, true);
    defer z.rig.deinit();
    const p = &z.rig.patch;
    p.rec.state = .recording;
    try frameSized(&out.writer, &z.rig, "1-unedited", 1400, 870);
    try frameSized(&out.writer, &z.rig, "1-unedited-small", 1000, 700);
    p.stepField(.step_mv, -1, false);
    p.stepField(.first_mv, 1, true);
    p.stepField(.count, -1, false);
    p.stepField(.step_ms, 1, false);
    p.stepField(.interval_ms, 1, false);
    try frameSized(&out.writer, &z.rig, "2-edited", 1400, 870);
    try frameSized(&out.writer, &z.rig, "2-edited-small", 1000, 700);
    p.startTyping(.first_mv);
    var in: Input = .{};
    @memcpy(in.text[0..3], "-12");
    in.text_len = 3;
    p.takeEntryKeys(&in);
    try frameSized(&out.writer, &z.rig, "3-typing", 1400, 870);
    typeValue(p, "");
    try frameSized(&out.writer, &z.rig, "4-refused-limit", 1400, 870);
    try frameSized(&out.writer, &z.rig, "4-refused-limit-small", 1000, 700);
    p.revertProtocol();
    p.startTyping(.step_ms);
    typeValue(p, "5000");
    p.startTyping(.interval_ms);
    typeValue(p, "6000");
    try frameSized(&out.writer, &z.rig, "5-refused-long", 1400, 870);
    try frameSized(&out.writer, &z.rig, "5-refused-long-small", 1000, 700);
    // The test pulse's screen, with the Cell's numbers, and a run under way.
    p.revertProtocol();
    p.setView(.sealing);
    try frameSized(&out.writer, &z.rig, "6-pulse-screen", 1400, 870);
    try frameSized(&out.writer, &z.rig, "6-pulse-screen-small", 1000, 700);
    p.setField(.count, 6);
    p.setField(.step_ms, 200);
    p.setField(.interval_ms, 1000);
    p.runProtocol();
    z.rig.takeProtocol();
    z.rig.feed(1.6);
    try frameSized(&out.writer, &z.rig, "7-running", 1400, 870);
    try frameSized(&out.writer, &z.rig, "7-running-small", 1000, 700);
    const file = try std.Io.Dir.cwd().createFile(testing.io, std.mem.span(path), .{});
    defer file.close(testing.io);
    try file.writeStreamingAll(testing.io, out.written());
}

const second_protocol = "name = \"pair\"\nkind = \"steps\"\nfirst_mv = -4\nstep_mv = 8\ncount = 2\npre_ms = 20\nstep_ms = 50\npost_ms = 30\ninterval_ms = 300\n";

/// A press of the minus (0) or plus (1) button of a value, with Shift or not.
fn pressField(rig: *TestRig, field: protocol.Field, which: usize, shift: bool) !void {
    testing.allocator.free(try rig.draw());
    const box = rig.patch.field_boxes[@backingInt(field)][which];
    try testing.expect(box[2] > 0);
    var in: Input = .{ .shift = shift };
    in.clicks = 1;
    rig.patch.input(&in, box[0] + box[2] / 2, box[1] + box[3] / 2);
    testing.allocator.free(try rig.draw());
}

test "the protocol's values are changed in the window by their buttons, the wheel and by typing; the summary and the gap between steps follow; nothing is asked of the 1401 or written" {
    var rig: TestRig = undefined;
    try rig.init();
    defer rig.deinit();
    try rig.useProtocols(&.{.{ "iv-steps.toml", protocol.example }});
    const p = &rig.patch;
    rig.feed(0.3);
    var text = try rig.draw();
    try TestRig.expectHas(text, "11 sweeps, -10 to +10 mV, 100 ms, every 500 ms");
    try TestRig.expectHas(text, "as iv-steps.toml has them (1 of 1)");
    try TestRig.expectHas(text, "(start to start)");
    try TestRig.expectHas(text, "400 ms between steps");
    try testing.expect(!TestRig.has(text, "edited") and !TestRig.has(text, "revert"));
    try testing.expect(p.values_shown and p.prepost_shown and p.canRun() and !p.protocolEdited());
    testing.allocator.free(text);

    // Each by its buttons: 1 mV, or 5 with Shift; the count by 1; times along 10, 20, 50.
    try pressField(&rig, .step_mv, 0, false);
    try testing.expectEqual(1, p.workingProtocol().?.step_mv);
    try pressField(&rig, .first_mv, 1, true);
    try testing.expectEqual(-5, p.workingProtocol().?.first_mv);
    try pressField(&rig, .count, 0, false);
    try testing.expectEqual(10, p.workingProtocol().?.count);
    try pressField(&rig, .step_ms, 1, false);
    try testing.expectEqual(200, p.workingProtocol().?.step_ms);
    try pressField(&rig, .interval_ms, 1, false);
    try testing.expectEqual(1000, p.workingProtocol().?.interval_ms);
    try pressField(&rig, .pre_ms, 1, false);
    try testing.expectEqual(50, p.workingProtocol().?.pre_ms);
    try pressField(&rig, .post_ms, 0, false);
    try testing.expectEqual(50, p.workingProtocol().?.post_ms);
    text = try rig.draw();
    try TestRig.expectHas(text, "10 sweeps, -5 to +4 mV, 200 ms, every 1000 ms");
    try TestRig.expectHas(text, "800 ms between steps");
    try TestRig.expectHas(text, "edited");
    try TestRig.expectHas(text, "revert");
    // The file's own, dim beside revert.
    try TestRig.expectSays(text, "to iv-steps.toml: 11 sweeps, -10 to +10 mV, 100 ms,");
    try TestRig.expectHas(text, "-5 mV");
    try TestRig.expectHas(text, "+1 mV");
    try testing.expect(p.protocolEdited() and p.canRun());
    testing.allocator.free(text);

    // The wheel over a value: one step of it.
    const box = p.value_boxes[@backingInt(protocol.Field.count)];
    var in: Input = .{ .scroll_y = -15 };
    p.input(&in, box[0] + 5, box[1] + 5);
    testing.allocator.free(try rig.draw());
    try testing.expectEqual(11, p.workingProtocol().?.count);

    // Typed: a press on the number, the digits, Enter. While it is typed no key goes
    // anywhere else (n would be Run), and Esc leaves the value as it was.
    try rig.press(&p.value_boxes[@backingInt(protocol.Field.first_mv)]);
    try testing.expectEqual(protocol.Field.first_mv, p.typing.?);
    in = .{};
    in.keys[0] = .{ .char = 'n' };
    in.num_keys = 1;
    @memcpy(in.text[0..5], "n-7.5");
    in.text_len = 5;
    p.takeEntryKeys(&in);
    try testing.expectEqual(0, in.num_keys);
    try testing.expectEqual(0, in.text_len);
    text = try rig.draw();
    try TestRig.expectHas(text, "-7.5_");
    testing.allocator.free(text);
    typeValue(p, "");
    try testing.expect(p.typing == null);
    try testing.expectEqual(-7.5, p.workingProtocol().?.first_mv);
    try rig.press(&p.value_boxes[@backingInt(protocol.Field.count)]);
    in = .{};
    in.text[0] = '3';
    in.text_len = 1;
    in.keys[0] = .{ .named = .escape };
    in.num_keys = 1;
    p.takeEntryKeys(&in);
    try testing.expect(p.typing == null and in.num_keys == 0);
    try testing.expectEqual(11, p.workingProtocol().?.count);
    // A press elsewhere leaves it too.
    try rig.press(&p.value_boxes[@backingInt(protocol.Field.count)]);
    try testing.expect(p.typing != null);
    try rig.press(&p.view_boxes[0]);
    try testing.expect(p.typing == null);
    // A number no protocol file may hold is not taken, and it says what may be.
    try rig.press(&p.value_boxes[@backingInt(protocol.Field.count)]);
    typeValue(p, "401");
    try testing.expectEqual(11, p.workingProtocol().?.count);
    text = try rig.draw();
    try TestRig.expectSays(text, "not taken: 401 steps.");
    testing.allocator.free(text);

    // revert: the file's values, and nothing marked.
    try rig.press(&p.revert_box);
    try testing.expect(!p.protocolEdited() and p.n_edits == 0);
    text = try rig.draw();
    try TestRig.expectHas(text, "11 sweeps, -10 to +10 mV, 100 ms, every 500 ms");
    try testing.expect(!TestRig.has(text, "edited") and !TestRig.has(text, "revert"));
    testing.allocator.free(text);
    // Back at the file's value by the buttons: not changed either.
    try pressField(&rig, .count, 1, false);
    try testing.expect(p.protocolEdited());
    try pressField(&rig, .count, 0, false);
    try testing.expect(!p.protocolEdited() and p.n_edits == 0);

    // All of that asked nothing of the 1401, and the file is as it was.
    try testing.expect(p.takeProtocol() == null and p.takeRequest() == null and rig.runs_asked == 0);
    var buf: [600]u8 = undefined;
    try testing.expectEqualStrings(protocol.example, try rig.dir.?.dir.readFile(testing.io, "iv-steps.toml", &buf));
}

test "a value that Run would refuse is refused as it is set: which check and what is allowed, and Run does nothing by its button or its key until the value is allowed again" {
    var rig: TestRig = undefined;
    try rig.init();
    defer rig.deinit();
    try rig.useProtocols(&.{.{ "iv-steps.toml", protocol.example }});
    const p = &rig.patch;
    rig.feed(0.3);
    testing.allocator.free(try rig.draw());
    // A level beyond the limit (500 mV at 20 mV/V: 10 mV at the cell).
    p.setField(.first_mv, -12);
    var text = try rig.draw();
    try TestRig.expectSays(text, "Run is off: sweep 1 is -12 mV at the cell.");
    try TestRig.expectSays(text, "allows -10 to +10 mV");
    testing.allocator.free(text);
    try testing.expect(!p.canRun());
    try rig.press(&p.run_box);
    try testing.expect(p.takeProtocol() == null and !p.protocolRunning());
    rig.keyAt('n', 100, 300);
    try testing.expect(p.takeProtocol() == null and !p.protocolRunning());
    // The pulse and the screen are as they were.
    try testing.expect(p.on and p.view == .sealing and p.takeRequest() == null);
    p.revertProtocol();
    try testing.expect(p.canRun());

    // A step longer than the stretch of memory plays (800 ms here, less 150).
    p.setField(.interval_ms, 2000);
    p.setField(.step_ms, 700);
    text = try rig.draw();
    try TestRig.expectSays(text, "Run is off: a step of 700 ms is too long. At most 650");
    testing.allocator.free(text);
    try testing.expect(!p.canRun());
    // The buttons do not go beyond the longest step.
    p.setField(.step_ms, 500);
    p.stepField(.step_ms, 1, false);
    try testing.expectEqual(650, p.workingProtocol().?.step_ms);
    try testing.expect(p.canRun());

    // An interval too short for the step.
    p.setField(.interval_ms, 700);
    text = try rig.draw();
    try TestRig.expectSays(text, "Run is off: every 700 ms is too short for these");
    try TestRig.expectSays(text, "800 ms or more");
    try TestRig.expectHas(text, "50 ms between steps");
    testing.allocator.free(text);
    try testing.expect(!p.canRun());
    p.revertProtocol();

    // More samples than a run may hold.
    p.setField(.interval_ms, 100_000);
    p.setField(.pre_ms, 60_000);
    p.setField(.count, 400);
    p.setField(.step_mv, 0);
    text = try rig.draw();
    try TestRig.expectSays(text, "a run may hold");
    testing.allocator.free(text);
    try testing.expect(!p.canRun());
    rig.keyAt('n', 100, 300);
    try testing.expect(p.takeProtocol() == null and rig.runs_asked == 0);

    // Allowed again: the key runs it, with the values shown.
    p.revertProtocol();
    p.setField(.count, 3);
    rig.keyAt('n', 100, 300);
    try testing.expect(p.protocolRunning());
    rig.takeProtocol();
    try testing.expectEqual(1, rig.runs_asked);
    try testing.expectEqual(3, rig.asked.?.run.p.count);
}

test "the changed values are kept for each protocol across choosing another and reload; a file that changed on disk under them is said, and revert takes it as it is now" {
    var rig: TestRig = undefined;
    try rig.init();
    defer rig.deinit();
    try rig.useProtocols(&.{ .{ "iv-steps.toml", protocol.example }, .{ "pair.toml", second_protocol } });
    const p = &rig.patch;
    rig.feed(0.3);
    testing.allocator.free(try rig.draw());
    try testing.expectEqualStrings("IV steps", p.workingProtocol().?.name());
    p.setField(.count, 5);
    p.chooseProtocol(1);
    try testing.expectEqualStrings("pair", p.workingProtocol().?.name());
    try testing.expect(!p.protocolEdited());
    var text = try rig.draw();
    try TestRig.expectHas(text, "2 sweeps, -4 to +4 mV, 50 ms, every 300 ms");
    testing.allocator.free(text);
    p.setField(.step_ms, 60);
    p.chooseProtocol(-1);
    try testing.expectEqual(5, p.workingProtocol().?.count);
    try testing.expect(p.protocolEdited());
    p.chooseProtocol(1);
    try testing.expectEqual(60, p.workingProtocol().?.step_ms);
    p.chooseProtocol(-1);

    // reload, the files as they were: the values stay, and nothing is said.
    try rig.press(&p.reload_box);
    try testing.expectEqual(5, p.workingProtocol().?.count);
    try testing.expect(!p.fileChangedUnderEdits());
    text = try rig.draw();
    try testing.expect(!TestRig.says(text, "changed on disk"));
    try TestRig.expectHas(text, "5 sweeps, -10 to -2 mV, 100 ms, every 500 ms");
    testing.allocator.free(text);

    // The file is written anew by someone: the values here stay, and it is said.
    const changed = "name = \"IV steps\"\nkind = \"steps\"\nfirst_mv = -8\nstep_mv = 2\ncount = 9\npre_ms = 20\nstep_ms = 50\npost_ms = 80\ninterval_ms = 500\n";
    try rig.dir.?.dir.writeFile(testing.io, .{ .sub_path = "iv-steps.toml", .data = changed });
    try rig.press(&p.reload_box);
    try testing.expectEqual(5, p.workingProtocol().?.count);
    try testing.expectEqual(-10, p.workingProtocol().?.first_mv);
    try testing.expect(p.fileChangedUnderEdits() and p.protocolEdited());
    text = try rig.draw();
    try TestRig.expectSays(text, "The file changed on disk: your values are kept.");
    try TestRig.expectSays(text, "to iv-steps.toml: 9 sweeps, -8 to +8 mV, 50 ms, every");
    testing.allocator.free(text);
    // What would be played is still the window's, and says both.
    p.runProtocol();
    rig.takeProtocol();
    const req = rig.asked.?.run;
    try testing.expect(req.edited);
    try testing.expectEqual(5, req.p.count);
    try testing.expectEqual(100, req.p.step_ms);
    try testing.expectEqual(9, req.file_p.count);
    try testing.expectEqual(50, req.file_p.step_ms);
    try testing.expectEqualSlices(u8, &p.chosenEntry().?.request.sha256, &req.sha256);
    rig.feed(4.0);
    try testing.expectEqual(protocol.State.completed, p.proto.state);
    // revert takes the file as it is now.
    try rig.press(&p.revert_box);
    try testing.expect(!p.protocolEdited() and !p.fileChangedUnderEdits());
    try testing.expectEqual(9, p.workingProtocol().?.count);
    try testing.expectEqual(50, p.workingProtocol().?.step_ms);
    // The other protocol's values were not touched by any of it.
    p.chooseProtocol(1);
    try testing.expectEqual(60, p.workingProtocol().?.step_ms);
    // A file that becomes what the window has is no longer changed from it; one that
    // is taken away takes its values with it.
    const same = "name = \"pair\"\nkind = \"steps\"\nfirst_mv = -4\nstep_mv = 8\ncount = 2\npre_ms = 20\nstep_ms = 60\npost_ms = 30\ninterval_ms = 300\n";
    try rig.dir.?.dir.writeFile(testing.io, .{ .sub_path = "pair.toml", .data = same });
    try rig.press(&p.reload_box);
    try testing.expect(!p.protocolEdited() and p.n_edits == 0);
    // dimna wrote nothing there: the two files, as they were written above.
    var buf: [600]u8 = undefined;
    try testing.expectEqualStrings(changed, try rig.dir.?.dir.readFile(testing.io, "iv-steps.toml", &buf));
    try testing.expectEqualStrings(same, try rig.dir.?.dir.readFile(testing.io, "pair.toml", &buf));
    var it = rig.dir.?.dir.iterate();
    var files: usize = 0;
    while (try it.next(testing.io)) |_| files += 1;
    try testing.expectEqual(2, files);
}

test "Run plays the values shown and says they were changed; while it plays no value changes, by button, wheel, typing or revert; m stops it; an unchanged protocol says so" {
    var rig: TestRig = undefined;
    try rig.init();
    defer rig.deinit();
    try rig.useProtocols(&.{.{ "iv-steps.toml", protocol.example }});
    const p = &rig.patch;
    rig.feed(0.3);
    testing.allocator.free(try rig.draw());
    // As the file has it.
    rig.keyAt('n', 100, 300);
    rig.takeProtocol();
    try testing.expect(!rig.asked.?.run.edited);
    try testing.expectEqual(11, rig.asked.?.run.p.count);
    // m, with the pointer over the traces: stopped.
    rig.feed(1.0);
    try testing.expect(p.protocolRunning());
    rig.keyAt('m', 100, 300);
    try testing.expectEqual(dimna.types.ProtocolCommand.stop, p.takeProtocol().?);
    rig.patch.proto_ask = .stop;
    rig.takeProtocol();
    rig.feed(0.5);
    try testing.expect(!p.protocolRunning());

    // Changed, then run by the button.
    p.setField(.first_mv, -6);
    p.setField(.count, 4);
    p.setField(.step_ms, 200);
    p.setField(.interval_ms, 1000);
    try rig.press(&p.run_box);
    rig.takeProtocol();
    const req = rig.asked.?.run;
    try testing.expect(req.edited);
    try testing.expectEqual(-6, req.p.first_mv);
    try testing.expectEqual(4, req.p.count);
    try testing.expectEqual(200, req.p.step_ms);
    try testing.expectEqual(1000, req.p.interval_ms);
    try testing.expectEqualStrings("IV steps", req.p.name());
    try testing.expectEqual(-10, req.file_p.first_mv);
    try testing.expectEqual(11, req.file_p.count);
    try testing.expectEqual(100, req.file_p.step_ms);
    try testing.expectEqualSlices(u8, &p.chosenEntry().?.request.sha256, &req.sha256);
    rig.feed(1.5);
    try testing.expect(p.protocolRunning());
    const text = try rig.draw();
    defer testing.allocator.free(text);
    try TestRig.expectHas(text, "(not while it plays)");
    // Nothing moves a value now.
    const was = p.workingProtocol().?;
    try pressField(&rig, .count, 1, false);
    try pressField(&rig, .first_mv, 0, true);
    var in: Input = .{ .scroll_y = -15 };
    const box = p.value_boxes[@backingInt(protocol.Field.count)];
    p.input(&in, box[0] + 5, box[1] + 5);
    testing.allocator.free(try rig.draw());
    try rig.press(&p.value_boxes[@backingInt(protocol.Field.step_ms)]);
    try testing.expect(p.typing == null);
    p.setField(.count, 9);
    p.stepField(.count, 1, false);
    try rig.press(&p.revert_box);
    p.revertProtocol();
    try testing.expect(protocol.sameValues(&was, &p.workingProtocol().?) and p.protocolEdited());
    // A second Run by its key while one plays: nothing.
    const runs = rig.runs_asked;
    rig.keyAt('n', 100, 300);
    rig.takeProtocol();
    try testing.expectEqual(runs, rig.runs_asked);
    // Over: the values change again.
    rig.feed(4.0);
    try testing.expectEqual(protocol.State.completed, p.proto.state);
    try pressField(&rig, .count, 1, false);
    try testing.expectEqual(5, p.workingProtocol().?.count);
}

test "the column gives way where the window is low: at 1400 x 870 and at 1000 x 700 nothing of it is under the window's edge, with the Cell open or folded, values changed and a run refused" {
    var z: ZoomRig = .{};
    try z.init(.{ .ra = 10, .rm = 503, .cm = 33, .noise = 1.2 }, true);
    defer z.rig.deinit();
    const p = &z.rig.patch;
    for ([_]u8{ 0, 1, 2 }) |state| {
        if (state == 1) {
            p.setField(.count, 10);
            p.setField(.interval_ms, 1000);
        }
        if (state == 2) p.setField(.first_mv, -12);
        for ([_]Screen{ .steps, .sealing }) |screen| {
            p.setView(screen);
            for ([_][2]u32{ .{ 1400, 870 }, .{ 1000, 700 } }) |size| {
                const text = try z.rig.drawAt(size[0], size[1]);
                defer testing.allocator.free(text);
                try testing.expect(p.column_end <= @as(f32, @floatFromInt(size[1])));
                // Every quad of the frame is inside the window.
                for (0..z.rig.quads) |q| {
                    for (z.rig.vertices[q * 6 ..][0..6]) |v| try testing.expect(v.pos[1] <= @as(f32, @floatFromInt(size[1])) + 0.5 and v.pos[0] <= @as(f32, @floatFromInt(size[0])) + 0.5);
                }
                try TestRig.expectHas(text, "Protocol");
                try TestRig.expectHas(text, "Run");
                if (size[1] == 870) {
                    // The default window: the Cell, the values and the plot together.
                    try testing.expect(p.cell_shown and p.values_shown);
                    if (screen == .steps) try testing.expect(p.plot_shown);
                } else if (screen == .steps) {
                    // The low one, under the sweeps: the Cell folds first, and the values stay.
                    try testing.expect(!p.cell_shown and p.values_shown and !p.plot_shown);
                    try TestRig.expectHas(text, "test pulse off: DAC 0 is at 0 V");
                }
            }
        }
    }
    // The headings fold and open by a press, and stay as they were put.
    p.setView(.steps);
    try z.rig.press(&p.iv_box);
    try z.frame();
    try testing.expect(!p.plot_shown and p.iv_fold == .closed);
    try z.rig.press(&p.iv_box);
    try z.frame();
    try testing.expect(p.plot_shown and p.iv_fold == .open);
    try z.rig.press(&p.values_box);
    try z.frame();
    try testing.expect(!p.values_shown);
    try testing.expect(p.field_boxes[0][0][2] == 0);
    try z.rig.press(&p.values_box);
    try z.frame();
    try testing.expect(p.values_shown);
    try z.rig.press(&p.cell_heading_box);
    try z.frame();
    try testing.expect(!p.cell_shown and p.on_box[2] == 0);
    try z.rig.press(&p.cell_heading_box);
    try z.frame();
    try testing.expect(p.cell_shown and p.on_box[2] > 0);
}

/// The right button there (`pressed`: it went down now), held or not, and a frame.
fn rightAt(z: *ZoomRig, x: f32, y: f32, down: bool, pressed: bool) ![]u8 {
    var in: Input = .{ .right_down = down };
    if (pressed) in.right_clicks = 1;
    z.rig.patch.input(&in, x, y);
    return z.rig.draw();
}

fn keyFrame(z: *ZoomRig, key: @import("window.zig").Key, shift: bool) !void {
    var in: Input = .{ .shift = shift };
    in.keys[0] = key;
    in.num_keys = 1;
    z.rig.patch.input(&in, 100, 300);
    try z.frame();
}

test "the right button draws a box on the sweeps' current: its time and pA are what is shown when it is let go, exactly; on the command only its time; a small one is nothing" {
    var z: ZoomRig = .{};
    try z.init(.{ .rm = 500 }, true);
    defer z.rig.deinit();
    const p = &z.rig.patch;
    const cur = p.steps_boxes[0];
    const cmd = p.steps_boxes[1];
    p.steps_y = .{ .centre = 0, .step = 10 };
    try z.frame();
    const top = p.steps_plot.top;
    const height = p.steps_plot.bottom - top;
    // From pixel 231 (sample 1000) a quarter down the plot (+1000 pA of 2000) to pixel
    // 462 (sample 2000) five eighths down (-500 pA): held, the box says its spans.
    testing.allocator.free(try rightAt(&z, 231, top + height / 4, true, true));
    var text = try rightAt(&z, 462, top + height * 5 / 8, true, false);
    try TestRig.expectHas(text, "50.0 ms, 1500 pA");
    try testing.expect(p.box != null and !p.time.zoomed());
    try testing.expectEqual(Patch.StepsY{ .centre = 0, .step = 10 }, p.steps_y.?);
    testing.allocator.free(text);
    text = try rightAt(&z, 462, top + height * 5 / 8, false, false);
    try testing.expect(p.box == null);
    try testing.expectEqual([2]f64{ 1000, 2000 }, z.shown());
    // Top to bottom of the box, not a 1-2-5 value: 750 pA either side of +250.
    try testing.expectApproxEqAbs(250, p.steps_y.?.centre, 1e-6);
    try testing.expectApproxEqAbs(750, p.steps_y.?.half.?, 1e-6);
    // The labels are at round values all the same.
    try TestRig.expectHas(text, "1500 pA shown");
    try TestRig.expectHas(text, "0 pA");
    try TestRig.expectHas(text, "400 pA");
    try TestRig.expectHas(text, "-400 pA");
    try TestRig.expectHas(text, "800 pA");
    testing.allocator.free(text);
    // The wheel from there: the next 1-2-5 step closer, about the pointer.
    p.zoomY(-1, 0.5);
    try testing.expectEqual(Patch.StepsY{ .centre = 250, .step = 8 }, p.steps_y.?);
    try testing.expectEqual(500, p.steps_y.?.halfPa());
    // A grab keeps a box's scale as it is.
    p.steps_y = .{ .centre = 250, .step = 9, .half = 750 };
    p.panY(1);
    try testing.expectEqual(750, p.steps_y.?.half.?);
    try testing.expectApproxEqAbs(250 + 750.0 / 4.0, p.steps_y.?.centre, 1e-9);

    // Under 5 pixels either way: not a zoom.
    const before = p.sweepView();
    testing.allocator.free(try rightAt(&z, 300, top + 100, true, true));
    testing.allocator.free(try rightAt(&z, 500, top + 103, true, false));
    testing.allocator.free(try rightAt(&z, 500, top + 103, false, false));
    try testing.expectEqual(before, p.sweepView());
    testing.allocator.free(try rightAt(&z, 300, top + 100, true, true));
    testing.allocator.free(try rightAt(&z, 303, top + 200, true, false));
    testing.allocator.free(try rightAt(&z, 303, top + 200, false, false));
    try testing.expectEqual(before, p.sweepView());
    // A right click by itself: nothing, here or anywhere of the display.
    testing.allocator.free(try rightAt(&z, 300, top + 100, true, true));
    testing.allocator.free(try rightAt(&z, 300, top + 100, false, false));
    try testing.expectEqual(before, p.sweepView());
    try testing.expect(p.takeRequest() == null and p.takeProtocol() == null and p.takeEdit() == null);

    // On the command: the time only (of what is shown now: 1000 to 2000 over 924 px).
    testing.allocator.free(try rightAt(&z, 231, cmd[1] + 30, true, true));
    text = try rightAt(&z, 693, cmd[1] + 60, true, false);
    try TestRig.expectHas(text, "25.0 ms");
    testing.allocator.free(text);
    testing.allocator.free(try rightAt(&z, 693, cmd[1] + 60, false, false));
    try testing.expectEqual([2]f64{ 1250, 1750 }, z.shown());
    try testing.expectEqual(before.y, p.steps_y);
    _ = cur;
}

test "o and t keep the time base: closer than the whole sweep they move what is shown to the step's start or its end, at the place the usual onset view has it, and leave the pA alone" {
    var z: ZoomRig = .{};
    try z.init(.{ .rm = 500 }, true);
    defer z.rig.deinit();
    const p = &z.rig.patch;
    // The whole sweep shown: the usual 22 ms about the step's start (sample 400).
    p.showTime(.onset);
    try testing.expectEqual([2]f64{ 360, 800 }, z.shown());
    try testing.expectEqual(Patch.TimePart.onset, p.timeShown().?);
    p.showTime(.whole);
    // A time base of 10 ms (200 samples) set somewhere, and a scale.
    p.time.set(1500, 1700, 4000);
    p.steps_y = .{ .centre = 40, .step = 6 };
    try z.frame();
    try testing.expectEqual(null, p.timeShown());
    try keyFrame(&z, .{ .char = 'o' }, false);
    const lead = 200.0 * 2.0 / 22.0;
    try testing.expectApproxEqAbs(400 - lead, z.shown()[0], 1e-9);
    try testing.expectApproxEqAbs(600 - lead, z.shown()[1], 1e-9);
    try testing.expectEqual(Patch.TimePart.onset, p.timeShown().?);
    try keyFrame(&z, .{ .char = 't' }, false);
    try testing.expectApproxEqAbs(2400 - lead, z.shown()[0], 1e-9);
    try testing.expectApproxEqAbs(2600 - lead, z.shown()[1], 1e-9);
    try testing.expectEqual(Patch.TimePart.offset, p.timeShown().?);
    try testing.expectEqual(Patch.StepsY{ .centre = 40, .step = 6 }, p.steps_y.?);
    // The buttons do as the keys.
    try z.rig.press(&p.time_boxes[1]);
    try testing.expectApproxEqAbs(400 - lead, z.shown()[0], 1e-9);
    // A time base wider than the sweep has room for after the step's end: as far as it goes.
    p.time.set(0, 3000, 4000);
    p.showTime(.offset);
    try testing.expectEqual([2]f64{ 1000, 4000 }, z.shown());
    // The whole again, and from it the usual window again.
    try keyFrame(&z, .{ .char = 'w' }, false);
    try testing.expect(!p.time.zoomed());
    try keyFrame(&z, .{ .char = 't' }, false);
    try testing.expectEqual([2]f64{ 2360, 2800 }, z.shown());
}

test "u and Shift+u step back and forward through the sweeps' views: each change made at once is one, a run of wheel clicks or arrows is one once it rests, and other times forget them" {
    var z: ZoomRig = .{};
    try z.init(.{ .rm = 500 }, true);
    defer z.rig.deinit();
    const p = &z.rig.patch;
    const cur = p.steps_boxes[0];
    p.clock_ms = 10_000;
    try z.frame();
    const v0 = p.sweepView();
    try testing.expectEqual(Patch.SweepView{}, v0);
    try testing.expectEqual(1, p.views.len);
    // At the oldest and the newest: nothing.
    try keyFrame(&z, .{ .char = 'u' }, false);
    try keyFrame(&z, .{ .char = 'u' }, true);
    try testing.expectEqual(v0, p.sweepView());

    // A drag: one.
    try z.drag(231, 462, cur[1] + 200);
    const v1 = p.sweepView();
    try testing.expectEqual([2]f64{ 1000, 2000 }, v1.span.?);
    try testing.expectEqual(2, p.views.len);
    // o: one.
    try keyFrame(&z, .{ .char = 'o' }, false);
    const v2 = p.sweepView();
    try testing.expectEqual(3, p.views.len);
    // Three clicks of the wheel on the current, a tenth of a second apart: one, once
    // they have rested three quarters of a second.
    for (0..3) |_| {
        p.clock_ms += 100;
        try z.wheel(.{ .scroll_y = -15 }, 300, cur[1] + 200);
    }
    const v3 = p.sweepView();
    try testing.expect(v3.y != null and !std.meta.eql(v3, v2));
    p.clock_ms += 700;
    try z.frame();
    try testing.expectEqual(3, p.views.len);
    p.clock_ms += 100;
    try z.frame();
    try testing.expectEqual(4, p.views.len);
    // A run of arrows, and u before it has rested: the run is one all the same.
    for (0..4) |_| {
        p.clock_ms += 50;
        try keyFrame(&z, .{ .named = .right }, false);
    }
    try keyFrame(&z, .{ .named = .up }, false);
    const v4 = p.sweepView();
    try testing.expect(!std.meta.eql(v4, v3));
    try keyFrame(&z, .{ .char = 'u' }, false);
    try testing.expectEqual(v3, p.sweepView());
    try testing.expectEqual(5, p.views.len);
    try keyFrame(&z, .{ .char = 'u' }, false);
    try testing.expectEqual(v2, p.sweepView());
    try keyFrame(&z, .{ .char = 'u' }, false);
    try testing.expectEqual(v1, p.sweepView());
    try keyFrame(&z, .{ .char = 'u' }, false);
    try testing.expectEqual(v0, p.sweepView());
    try keyFrame(&z, .{ .char = 'u' }, false);
    try testing.expectEqual(v0, p.sweepView());
    // Forward again, to the newest and no further. Stepping is not a change itself.
    for ([_]Patch.SweepView{ v1, v2, v3, v4, v4 }) |want| {
        p.clock_ms += 2000;
        try keyFrame(&z, .{ .char = 'u' }, true);
        try testing.expectEqual(want, p.sweepView());
    }
    try testing.expectEqual(5, p.views.len);

    // Back twice, then a new change: what was ahead is dropped.
    try keyFrame(&z, .{ .char = 'u' }, false);
    try keyFrame(&z, .{ .char = 'u' }, false);
    try testing.expectEqual(v2, p.sweepView());
    try keyFrame(&z, .{ .char = 'f' }, false);
    const v5 = p.sweepView();
    try testing.expect(!std.meta.eql(v5, v2));
    try testing.expectEqual(4, p.views.len);
    try keyFrame(&z, .{ .char = 'u' }, true);
    try testing.expectEqual(v5, p.sweepView());
    // A box, a grab, a and w are views too.
    const top = p.steps_plot.top;
    testing.allocator.free(try rightAt(&z, 200, top + 50, true, true));
    testing.allocator.free(try rightAt(&z, 500, top + 250, true, false));
    testing.allocator.free(try rightAt(&z, 500, top + 250, false, false));
    const v6 = p.sweepView();
    try testing.expectEqual(5, p.views.len);
    try keyFrame(&z, .{ .char = 'a' }, false);
    try keyFrame(&z, .{ .char = 'w' }, false);
    try testing.expectEqual(v0, p.sweepView());
    try testing.expectEqual(7, p.views.len);
    try keyFrame(&z, .{ .char = 'u' }, false);
    try keyFrame(&z, .{ .char = 'u' }, false);
    try testing.expectEqual(v6, p.sweepView());
    // Ctrl+Z is not bound.
    var in: Input = .{ .ctrl = true };
    in.keys[0] = .{ .char = 'z' };
    in.num_keys = 1;
    p.input(&in, 100, 300);
    try z.frame();
    try testing.expectEqual(v6, p.sweepView());

    // The same protocol run again: the view and its history stay.
    p.runProtocol();
    z.rig.takeProtocol();
    z.rig.feed(6.0);
    try z.frame();
    try testing.expectEqual(v6, p.sweepView());
    try testing.expectEqual(7, p.views.len);
    // Another, of other times: the whole sweep, and nothing to go back to.
    p.chooseProtocol(1);
    p.runProtocol();
    z.rig.takeProtocol();
    z.rig.feed(1.0);
    try z.frame();
    try testing.expectEqual(v0, p.sweepView());
    try testing.expectEqual(1, p.views.len);
    try keyFrame(&z, .{ .char = 'u' }, false);
    try testing.expectEqual(v0, p.sweepView());
}

test "frames of the zoom box, written out when DIMNA_PATCH_BOX_OUT names a file: a box held on the current, and what it shows when let go" {
    const path = std.c.getenv("DIMNA_PATCH_BOX_OUT") orelse return;
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var z: ZoomRig = .{};
    try z.init(.{ .ra = 10, .rm = 503, .cm = 33, .noise = 1.2 }, true);
    defer z.rig.deinit();
    const p = &z.rig.patch;
    p.rec.state = .recording;
    const top = p.steps_plot.top;
    const height = p.steps_plot.bottom - top;
    // About the transient at the step's end.
    testing.allocator.free(try rightAt(&z, 540, top + height * 0.47, true, true));
    testing.allocator.free(try rightAt(&z, 640, top + height * 0.72, true, false));
    try stepsFrameAt(&out.writer, &z.rig, "1-box-held", .{ 640, top + height * 0.72 });
    testing.allocator.free(try rightAt(&z, 640, top + height * 0.72, false, false));
    try stepsFrameAt(&out.writer, &z.rig, "2-box-shown", .{ 640, top + height * 0.72 });
    try keyFrame(&z, .{ .char = 'o' }, false);
    try stepsFrameAt(&out.writer, &z.rig, "3-onset-same-time-base", .{ 400, 400 });
    try keyFrame(&z, .{ .char = 'u' }, false);
    try keyFrame(&z, .{ .char = 'u' }, false);
    try stepsFrameAt(&out.writer, &z.rig, "4-back-twice", .{ 400, 400 });
    const file = try std.Io.Dir.cwd().createFile(testing.io, std.mem.span(path), .{});
    defer file.close(testing.io);
    try file.writeStreamingAll(testing.io, out.written());
}

/// The imitated amplifier read by a poller on a clock of the test's: `step` reads it
/// once more and gives the patch display what was read, as main.zig does every turn.
const AmpRig = struct {
    fake: dimna.multiclamp_fake.FakeAmp = .{},
    clock: dimna.ced1401_fake.ManualClock = .{},
    poller: mc_poll.Poller = undefined,
    /// As the tests' config: Im1 at 2000 pA/V, the command at 20 mV/V.
    expect: mc_poll.Expect = .{ .primary = .{ .units = .pA, .per_volt = 2000 }, .command_mv_per_v = 20, .channel = 0 },
    /// The scales follow the amplifier (main.zig), or stay the config's.
    follow: bool = false,
    scales: ?mc_poll.Scales = null,

    fn init(self: *AmpRig) void {
        self.fake.clock = self.clock.clock();
        self.poller = .init(.{});
        self.poller.opener = self.fake.opener();
        self.poller.clock = self.clock.clock();
        self.poller.wall = struct {
            fn f(out: *[8]u8) void {
                out.* = "14:16:08".*;
            }
        }.f;
        @memcpy(self.expect.name_buf[0..3], "Im1");
        self.expect.name_len = 3;
    }

    fn step(self: *AmpRig, p: *Patch) void {
        self.clock.now_ns += self.poller.step();
        self.show(p);
    }

    /// What main.zig does with the snapshot every turn: given to the patch display, and
    /// the scales followed (`follow`: as with a 1401's source).
    fn show(self: *AmpRig, p: *Patch) void {
        var snap: mc_poll.Snapshot = .{};
        var seen: u32 = 0;
        _ = self.poller.read(&snap, &seen);
        p.amp_gate = &self.poller;
        p.setAmplifier(&snap, &self.expect);
        if (self.follow) {
            if (self.scales == null) self.scales = .fromConfig(&self.expect);
            self.scales = self.scales.?.follow(&self.expect, &snap);
            p.setScales(self.scales.?);
        }
    }
};

test "the Amplifier section: no amplifier is one line; answering, a line of its settings, the amplifier in the first row, and open every setting read and the meters; a press in it sends nothing to the amplifier but by Apply" {
    var z: ZoomRig = .{};
    try z.init(.{ .ra = 10, .rm = 503, .cm = 33, .noise = 1.2 }, true);
    defer z.rig.deinit();
    const p = &z.rig.patch;
    p.setView(.sealing);
    // No [multiclamp] table, and a table with no amplifier found: one line, nothing to open.
    var text = try z.rig.draw();
    try TestRig.expectSays(text, "Amplifier");
    try TestRig.expectSays(text, "no amplifier");
    try testing.expect(std.mem.indexOf(u8, text, "700B") == null);
    try testing.expectEqual(0, p.amp_heading_box[2]);
    testing.allocator.free(text);
    var amp: AmpRig = .{};
    amp.init();
    amp.fake.present = false;
    amp.step(p);
    text = try z.rig.draw();
    try TestRig.expectSays(text, "no amplifier");
    try testing.expect(std.mem.indexOf(u8, text, "700B") == null and !p.amp_shown);
    testing.allocator.free(text);

    // Found: the summary beside the heading, and the amplifier among the instruments.
    amp.fake.present = true;
    while (!p.amp.answering()) amp.step(p);
    p.amp_fold = .closed;
    text = try z.rig.draw();
    try TestRig.expectSays(text, "VC \u{B7} 500 M? \u{B7} gain 1 \u{B7} 10 kHz \u{B7} hold 0 mV");
    try TestRig.expectSays(text, "simulated CED Power1401 20 kHz \u{B7} MultiClamp 700B ch 1");
    try testing.expect(std.mem.indexOf(u8, text, "Rs comp") == null and std.mem.indexOf(u8, text, "config says") == null);
    testing.allocator.free(text);

    // Its heading opens it: every setting read, in the words of PROTOCOL.md's scales.
    try z.rig.press(&p.amp_heading_box);
    try testing.expectEqual(Fold.open, p.amp_fold);
    text = try z.rig.draw();
    try testing.expect(p.amp_shown);
    for ([_][]const u8{
        "VC   voltage clamp \u{B7} Rf 500 M?", "0 mV",
        "with pipette offset",                 "2000 pA/V",
        "Bessel \u{B7} DC",                    "10 kHz",
        "gain 1 \u{B7} lowpass bypass",        "20 mV/V",
        "off \u{B7} 32.9 pF \u{B7} 10.01 M?",  "1.02 kHz \u{B7} corr code 0 \u{B7} pred code 0",
        "0 pF \u{B7} 0.5 \u{B5}s",             "0 pF \u{B7} 10 \u{B5}s",
        "Vm -0.2 mV     Im 1.7 pA",            "s/n 00123456 \u{B7} firmware 2.0.00.25",
        "off \u{B7} 40.95 G?",
    }) |string| try TestRig.expectSays(text, string);
    testing.allocator.free(text);
    // A press anywhere in the open section but on Apply sends nothing to the amplifier:
    // a step only makes a value pending (here let go again at once, as Esc does).
    const commands = amp.fake.commands;
    var y = p.amp_heading_box[1] + p.amp_heading_box[3] + 6;
    while (y < p.amp_heading_box[1] + 250) : (y += 9) {
        var x: f32 = p.amp_heading_box[0];
        while (x < 1380) : (x += 37) {
            if (y >= p.column_end) break;
            var in: Input = .{};
            in.clicks = 1;
            const fold = p.amp_fold;
            const proto_y = p.values_box[1];
            if (proto_y > 0 and y >= proto_y - 30) break;
            p.input(&in, x, y);
            try z.frame();
            try testing.expectEqual(fold, p.amp_fold);
            try testing.expect(p.takeEdit() == null and p.takeRequest() == null);
            p.ampDiscard();
        }
    }
    try testing.expectEqual(commands, amp.fake.commands);
    try testing.expectEqual(0, amp.fake.not_questions);

    // Current clamp: the bridge and the neutralization in the whole cell's place.
    amp.fake.setInt("<M1C?>", 1);
    amp.step(p);
    amp.step(p);
    text = try z.rig.draw();
    try TestRig.expectSays(text, "current clamp");
    try TestRig.expectSays(text, "Cp neut");
    try TestRig.expectSays(text, "bridge");
    // The command's panel does not call the DAC a potential at the cell.
    try TestRig.expectSays(text, "DAC 0 read back: the amplifier is in current clamp, so it is no potential at the cell");
    try testing.expect(!TestRig.says(text, "command at the cell"));
    try testing.expect(std.mem.indexOf(u8, text, "Rs comp") == null);
    testing.allocator.free(text);

    // Unplugged: since when, in the section whether open or not; no longer an instrument.
    amp.fake.present = false;
    amp.step(p);
    text = try z.rig.draw();
    try TestRig.expectSays(text, "amplifier not answering since 14:16:08");
    try TestRig.expectSays(text, "as last read:");
    try testing.expect(std.mem.indexOf(u8, text, "MultiClamp 700B ch 1") == null);
    testing.allocator.free(text);
    p.amp_fold = .closed;
    text = try z.rig.draw();
    try TestRig.expectSays(text, "amplifier not answering since 14:16:08");
    testing.allocator.free(text);
}

test "the config against the amplifier: a line where a volt of the current channel or of the command is not what the amplifier is set to, open or folded; none where they agree or the amplifier is silent" {
    var z: ZoomRig = .{};
    try z.init(.{ .ra = 10, .rm = 503, .cm = 33, .noise = 1.2 }, true);
    defer z.rig.deinit();
    const p = &z.rig.patch;
    var amp: AmpRig = .{};
    amp.init();
    amp.step(p);
    var text = try z.rig.draw();
    try testing.expect(std.mem.indexOf(u8, text, "config says") == null);
    testing.allocator.free(text);
    // The gain turned to 10, and the command to 100 mV/V.
    amp.fake.setInt("<O1P?>", 1);
    amp.fake.setInt("<I1G?>", 2);
    amp.step(p);
    for ([_]Fold{ .closed, .open, .auto }) |fold| {
        p.amp_fold = fold;
        for ([_][2]u32{ .{ 1400, 870 }, .{ 1000, 700 } }) |size| {
            text = try z.rig.drawAt(size[0], size[1]);
            defer testing.allocator.free(text);
            // Held open where the column has no room for both, they are said in one line.
            if (fold == .open) {
                try testing.expect(TestRig.says(text, "config says 2000 pA/V for Im1") or TestRig.says(text, "config, amplifier scales"));
                continue;
            }
            try TestRig.expectSays(text, "config says 2000 pA/V for Im1");
            try TestRig.expectSays(text, "config says 20 mV/V of command");
        }
    }
    amp.fake.present = false;
    amp.step(p);
    text = try z.rig.draw();
    try testing.expect(std.mem.indexOf(u8, text, "config says") == null);
    testing.allocator.free(text);
}

test "steps in mV chosen while the amplifier reports current clamp: the Protocol section says Run will be refused; in voltage clamp, or with the amplifier silent, nothing is said" {
    var z: ZoomRig = .{};
    try z.init(.{ .ra = 10, .rm = 503, .cm = 33, .noise = 1.2 }, true);
    defer z.rig.deinit();
    const p = &z.rig.patch;
    var amp: AmpRig = .{};
    amp.init();
    amp.step(p);
    var buf: [300]u8 = undefined;
    try testing.expectEqual(null, p.ampModeWarning(&buf));
    amp.fake.setInt("<M1C?>", 1);
    amp.step(p);
    const text = try z.rig.draw();
    defer testing.allocator.free(text);
    try TestRig.expectSays(text, "the amplifier is in current clamp (IC): this protocol's");
    try TestRig.expectSays(text, "Run will be refused");
    amp.fake.setInt("<M1C?>", 2);
    amp.step(p);
    try testing.expect(std.mem.indexOf(u8, p.ampModeWarning(&buf).?, "(I=0)") != null);
    amp.fake.present = false;
    amp.step(p);
    try testing.expectEqual(null, p.ampModeWarning(&buf));
}

/// A named key, as the window's loop gives it to the Amplifier section first.
fn ampKey(p: *Patch, key: @import("window.zig").Key.Named) void {
    var in: Input = .{};
    in.keys[0] = .{ .named = key };
    in.num_keys = 1;
    p.takeAmpKeys(&in);
}

test "the Amplifier section sets: a step is pending as 'was, will be', Apply or Enter sends Commander's command and reads it back, Esc lets it go; the holding with the pulse on but not in a protocol; the command sensitivity not while the DAC plays" {
    var z: ZoomRig = .{};
    try z.init(.{ .ra = 10, .rm = 503, .cm = 33, .noise = 1.2 }, true);
    defer z.rig.deinit();
    const p = &z.rig.patch;
    p.setView(.sealing);
    var amp: AmpRig = .{ .follow = true };
    amp.init();
    amp.step(p);
    p.amp_fold = .open;
    // The pulse plays: the holding is stepped all the same.
    p.setOn(true);
    _ = z.rig.take();
    try testing.expect(p.on);
    try z.rig.press(&p.amp_boxes[0][0]);
    var text = try z.rig.draw();
    try TestRig.expectSays(text, "was 0 mV, will be -5 mV");
    try TestRig.expectSays(text, "Apply   Enter");
    testing.allocator.free(text);
    try testing.expectEqual(0, amp.fake.sets);
    // Esc: let go, nothing sent.
    ampKey(p, .escape);
    text = try z.rig.draw();
    try testing.expect(!TestRig.says(text, "will be") and p.amp_pending == null);
    testing.allocator.free(text);
    // Two up, and Apply: one command, Commander's for +10 mV, and read back.
    try z.rig.press(&p.amp_boxes[0][1]);
    try z.rig.press(&p.amp_boxes[0][1]);
    try z.rig.press(&p.amp_apply_box);
    try testing.expectEqual(1, amp.fake.sets);
    try testing.expectEqualStrings("<I1A316>", amp.fake.setCommand(0));
    text = try z.rig.draw();
    try TestRig.expectSays(text, "set: holding 0 mV -> 10 mV");
    testing.allocator.free(text);
    // The holding typed: click on its value, the digits, Enter (pending), Enter (sent).
    try z.rig.press(&p.amp_value_box);
    try testing.expect(p.amp_typing);
    {
        var in: Input = .{};
        @memcpy(in.text[0..3], "-60");
        in.text_len = 3;
        in.keys[0] = .{ .named = .enter };
        in.num_keys = 1;
        p.takeAmpKeys(&in);
    }
    try testing.expectEqual(1, amp.fake.sets);
    text = try z.rig.draw();
    try TestRig.expectSays(text, "was 10 mV, will be -60 mV");
    testing.allocator.free(text);
    ampKey(p, .enter);
    try testing.expectEqualStrings("<I1A-1792>", amp.fake.setCommand(1));
    // The gain, by Enter, once a frame has drawn what it will be.
    amp.step(p);
    try z.rig.press(&p.amp_boxes[1][1]);
    ampKey(p, .enter);
    try testing.expectEqual(2, amp.fake.sets);
    try z.frame();
    ampKey(p, .enter);
    try testing.expectEqualStrings("<O1G1>", amp.fake.setCommand(2));
    // The command sensitivity while the pulse plays: refused, nothing pending or sent.
    try z.rig.press(&p.amp_boxes[3][1]);
    try testing.expect(p.amp_pending == null);
    text = try z.rig.draw();
    try TestRig.expectSays(text, "the command sensitivity is not changed while the DAC");
    testing.allocator.free(text);
    try testing.expectEqual(3, amp.fake.sets);
    // Off, then 100 mV/V: followed, the limit at the cell is five times, and 5 mV is
    // 50 mV at the DAC.
    p.setOn(false);
    try testing.expect(z.rig.take().?.on == false);
    try z.rig.press(&p.amp_boxes[3][1]);
    try z.rig.press(&p.amp_apply_box);
    try testing.expectEqualStrings("<I1G2>", amp.fake.setCommand(3));
    amp.show(p);
    try testing.expectEqual(100.0, p.o.command_mv_per_v);
    // dac_limit_mv = 500 stays: 5 mV at the cell a volt more of it.
    try testing.expectEqual(500, p.o.dac_limit_mv);
    try testing.expectEqual(50.0, p.maxAmplitude());
    p.setOn(true);
    try testing.expect(p.on);
    // (The imitated 1401's DAC: 50 mV is 328 counts at 5 V full scale.)
    z.rig.cmd_mv_per_v = 100;
    try testing.expectEqual(dimna.types.PulseCommand{ .on = true, .amplitude_mv = 5, .period_ms = 20 }, z.rig.take().?);
    try testing.expectEqual(328, z.rig.step);
    p.amp_fold = .closed;
    p.cell_fold = .open;
    text = try z.rig.draw();
    try TestRig.expectHas(text, "+50 mV on DAC 0; limit \u{B1}500 mV (\u{B1}50 mV at the cell)");
    testing.allocator.free(text);
    p.amp_fold = .open;
    p.cell_fold = .auto;
    p.setOn(false);
    _ = z.rig.take();
    // Off: the pulse is refused, and so is Run.
    try z.rig.press(&p.amp_boxes[3][0]);
    try z.rig.press(&p.amp_boxes[3][0]);
    try z.rig.press(&p.amp_apply_box);
    try testing.expectEqualStrings("<I1G0>", amp.fake.setCommand(4));
    amp.show(p);
    p.setOn(true);
    try testing.expect(!p.on);
    text = try z.rig.draw();
    try TestRig.expectSays(text, "pulse not switched on: the amplifier's");
    try testing.expect(std.mem.startsWith(u8, p.pulse_note_buf[0..p.pulse_note_len], "pulse not switched on: the amplifier's external command input is off"));
    testing.allocator.free(text);
    const runs = z.rig.runs_asked;
    p.runProtocol();
    z.rig.takeProtocol();
    try testing.expectEqual(runs, z.rig.runs_asked);
    // Back to 20 mV/V.
    try z.rig.press(&p.amp_boxes[3][1]);
    try z.rig.press(&p.amp_apply_box);
    try testing.expectEqualStrings("<I1G1>", amp.fake.setCommand(5));
    amp.show(p);
    try testing.expectEqual(20.0, p.o.command_mv_per_v);
    // A protocol running: the holding is not stepped, nor the command sensitivity.
    p.runProtocol();
    z.rig.takeProtocol();
    try testing.expectEqual(runs + 1, z.rig.runs_asked);
    z.rig.feed(0.2);
    try testing.expect(p.protocolRunning());
    p.setView(.sealing);
    try z.rig.press(&p.amp_boxes[0][0]);
    try testing.expect(p.amp_pending == null);
    text = try z.rig.draw();
    try TestRig.expectSays(text, "the holding is not changed while a protocol runs");
    testing.allocator.free(text);
    try testing.expectEqual(6, amp.fake.sets);
    // Every command that was not a question was one of those pressed for.
    try testing.expectEqual(6, amp.fake.not_questions);
}

test "a script's sets of the amplifier: none with a real one unless for the rig's check; after one that reads back otherwise, none more" {
    var z: ZoomRig = .{};
    try z.init(.{ .ra = 10, .rm = 503, .cm = 33, .noise = 1.2 }, true);
    defer z.rig.deinit();
    const p = &z.rig.patch;
    p.setView(.sealing);
    var amp: AmpRig = .{ .follow = true };
    amp.init();
    amp.step(p);
    // Not the imitated amplifier, nor the rig's check: nothing.
    p.amp_script_ok = false;
    p.ampScript(.{ .primary_gain = 2 });
    try testing.expectEqual(0, amp.fake.sets);
    p.amp_script_ok = true;
    p.ampScript(.{ .primary_gain = 2 });
    try testing.expectEqual(1, amp.fake.sets);
    amp.step(p);
    // Read back otherwise: said, and the script's later steps send nothing.
    amp.fake.ignore_sets = true;
    p.ampScript(.{ .primary_gain = 5 });
    try testing.expectEqual(2, amp.fake.sets);
    amp.fake.ignore_sets = false;
    try testing.expect(p.amp_script_stopped);
    p.ampScript(.{ .primary_gain = 1 });
    p.ampScript(.{ .holding_mv = -10 });
    try testing.expectEqual(2, amp.fake.sets);
    try testing.expectEqual(2, amp.fake.not_questions);
}

test "the Amplifier section's sets: none in current clamp or with the amplifier silent; a read-back that differs is said, and nothing more is sent" {
    var z: ZoomRig = .{};
    try z.init(.{ .ra = 10, .rm = 503, .cm = 33, .noise = 1.2 }, true);
    defer z.rig.deinit();
    const p = &z.rig.patch;
    p.setView(.sealing);
    var amp: AmpRig = .{ .follow = true };
    amp.init();
    amp.step(p);
    p.amp_fold = .open;
    testing.allocator.free(try z.rig.draw());
    try testing.expect(p.amp_boxes[1][1][2] > 0);
    // The amplifier sets another value than asked (here none): said once, not retried.
    amp.fake.ignore_sets = true;
    try z.rig.press(&p.amp_boxes[1][1]);
    try z.rig.press(&p.amp_apply_box);
    try testing.expectEqual(1, amp.fake.sets);
    var text = try z.rig.draw();
    try TestRig.expectSays(text, "primary_gain: asked for 2, and the amplifier reads back");
    try testing.expectEqualStrings("primary_gain: asked for 2, and the amplifier reads back 1 (sent <O1G1>). Nothing more is sent", p.amp_message_buf[0..p.amp_message_len]);
    testing.allocator.free(text);
    amp.fake.ignore_sets = false;
    // Current clamp: shown, with nothing to press.
    amp.fake.setInt("<M1C?>", 1);
    amp.step(p);
    amp.step(p);
    text = try z.rig.draw();
    defer testing.allocator.free(text);
    try testing.expectEqual(0, p.amp_boxes[1][1][2]);
    try testing.expect(!TestRig.says(text, "Apply"));
    p.ampStep(.gain, 1, false);
    try testing.expect(p.amp_pending == null);
    try testing.expectEqualStrings("set from here in voltage clamp only", p.amp_message_buf[0..p.amp_message_len]);
    // Not answering: nothing either.
    amp.fake.setInt("<M1C?>", 0);
    amp.fake.present = false;
    amp.step(p);
    amp.step(p);
    try testing.expectEqual(0, p.amp_boxes[1][1][2]);
    p.ampStep(.holding, -1, false);
    try testing.expect(p.amp_pending == null);
    try testing.expectEqualStrings("the amplifier is not answering: nothing can be set", p.amp_message_buf[0..p.amp_message_len]);
    try testing.expectEqual(1, amp.fake.not_questions);
}

test "a command in mV is refused unless the amplifier, asked at the press, says voltage clamp: the pulse's on and Run, in current clamp, I=0, or with the amplifier silent; with no [multiclamp] table nothing is asked" {
    var z: ZoomRig = .{};
    try z.init(.{ .ra = 10, .rm = 503, .cm = 33, .noise = 1.2 }, true);
    defer z.rig.deinit();
    const p = &z.rig.patch;
    p.setOn(false);
    _ = z.rig.take();
    // No table: as before.
    p.setOn(true);
    try testing.expect(p.on);
    p.setOn(false);
    _ = z.rig.take();
    var amp: AmpRig = .{};
    amp.init();
    amp.step(p);
    const runs = z.rig.runs_asked;
    // The snapshot says voltage clamp, the amplifier has just been switched: the mode
    // is asked afresh at the press.
    amp.fake.setInt("<M1C?>", 1);
    const asked = amp.fake.commands;
    p.setOn(true);
    try testing.expect(!p.on and p.takeRequest() == null);
    try testing.expect(amp.fake.commands > asked);
    var text = try z.rig.draw();
    try TestRig.expectSays(text, "pulse not switched on: the amplifier is in");
    try testing.expect(std.mem.startsWith(u8, p.pulse_note_buf[0..p.pulse_note_len], "pulse not switched on: the amplifier is in current clamp (IC), not voltage clamp"));
    testing.allocator.free(text);
    p.runProtocol();
    z.rig.takeProtocol();
    try testing.expectEqual(runs, z.rig.runs_asked);
    try testing.expect(std.mem.indexOf(u8, p.proto_message.get(), "refused: the amplifier is in current clamp (IC)") != null);
    amp.fake.setInt("<M1C?>", 2);
    p.setOn(true);
    try testing.expect(!p.on);
    // Silent: refused, and said how to go on.
    amp.fake.setInt("<M1C?>", 0);
    amp.fake.present = false;
    amp.step(p);
    p.setOn(true);
    try testing.expect(!p.on);
    text = try z.rig.draw();
    try TestRig.expectSays(text, "the amplifier is not answering");
    testing.allocator.free(text);
    p.runProtocol();
    z.rig.takeProtocol();
    try testing.expectEqual(runs, z.rig.runs_asked);
    try testing.expect(std.mem.indexOf(u8, p.proto_message.get(), "take the [multiclamp] table out of the config") != null);
    // Back, in voltage clamp: both go.
    amp.fake.present = true;
    amp.clock.now_ns += 3 * std.time.ns_per_s;
    amp.step(p);
    amp.step(p);
    try testing.expect(p.amp.answering());
    p.setOn(true);
    try testing.expect(p.on);
    p.runProtocol();
    z.rig.takeProtocol();
    try testing.expectEqual(runs + 1, z.rig.runs_asked);
    try testing.expectEqual(0, amp.fake.not_questions);
}

test "scales that follow the amplifier: a gain of 5 lets go of the window being measured, the strip has no point of mixed pulses, and the resistance is the same after; the amplifier silent keeps the last and says so" {
    var rig: TestRig = undefined;
    try rig.init();
    defer rig.deinit();
    rig.cell = .{ .ra = 10, .rm = 503, .cm = 33, .noise = 1.2 };
    const p = &rig.patch;
    _ = rig.take();
    rig.feed(1.6);
    try testing.expect(p.history_len >= 2);
    const r_before = p.result.?.resistance_mohm;
    try testing.expectApproxEqRel(513.0, r_before, 0.05);
    // Half way through a window, the gain goes to 5.
    rig.feed(0.25);
    try testing.expect(p.meter.len > 0 or p.meter.edges > 0);
    const points = p.history_len;
    var amp: AmpRig = .{ .follow = true };
    amp.init();
    amp.step(p);
    amp.fake.setInt("<O1G?>", 2);
    amp.step(p);
    rig.pa_per_v = 400;
    try testing.expectApproxEqRel(5.0 / 32768.0 * 400.0, p.o.pa_per_count, 1e-12);
    try testing.expectEqual(p.o.pa_per_count, p.meter.settings.pa_per_count);
    try testing.expectEqual(0, p.meter.windows);
    try testing.expect(p.settling);
    // The next point is of 25 pulses all at the new scale: the same resistance.
    rig.feed(0.7);
    try testing.expectEqual(points + 1, p.history_len);
    const newest = p.history[(p.history_head + p.history_len - 1) % p.history.len];
    try testing.expectApproxEqRel(r_before, newest.mohm, 0.05);
    for (0..p.history_len) |k| {
        const pt = p.history[(p.history_head + k) % p.history.len];
        try testing.expect(std.math.isNan(pt.mohm) or @abs(pt.mohm - r_before) < 0.05 * r_before);
    }
    // Silent: the last scales kept, and said.
    amp.fake.present = false;
    amp.step(p);
    try testing.expect(p.scales_stale);
    p.amp_fold = .closed;
    const text = try rig.draw();
    defer testing.allocator.free(text);
    try TestRig.expectSays(text, "scales kept as it last said: 400 pA/V, 20 mV/V");
}

test "the Amplifier section opened with a change pending: whole at 1400 x 870; at 1000 x 700 what cannot be set gives way and the change, its Apply and the Protocol's Run stay in the window, on both screens" {
    var z: ZoomRig = .{};
    try z.init(.{ .ra = 10, .rm = 503, .cm = 33, .noise = 1.2 }, true);
    defer z.rig.deinit();
    const p = &z.rig.patch;
    var amp: AmpRig = .{ .follow = true };
    amp.init();
    amp.step(p);
    p.amp_fold = .open;
    p.ampStep(.gain, 1, false);
    for ([_]Screen{ .sealing, .steps }) |screen| {
        p.setView(screen);
        for ([_][2]u32{ .{ 1400, 870 }, .{ 1000, 700 } }) |size| {
            const text = try z.rig.drawAt(size[0], size[1]);
            defer testing.allocator.free(text);
            try testing.expect(p.amp_shown);
            try TestRig.expectSays(text, "was 1, will be 2");
            try TestRig.expectSays(text, "Run");
            try testing.expect(p.amp_apply_box[2] > 0 and p.amp_apply_box[1] + p.amp_apply_box[3] <= @as(f32, @floatFromInt(size[1])));
            if (size[0] == 1400 and screen == .sealing) {
                try testing.expect(p.autoShown(.amp_details));
                try TestRig.expectSays(text, "whole cell");
            }
            for (0..z.rig.quads) |q| {
                for (z.rig.vertices[q * 6 ..][0..6]) |v| try testing.expect(v.pos[1] <= @as(f32, @floatFromInt(size[1])) + 0.5 and v.pos[0] <= @as(f32, @floatFromInt(size[0])) + 0.5);
            }
        }
    }
    try testing.expectEqual(0, amp.fake.not_questions);
}

test "a window too short for its panels draws without a fault: 150 and 240 pixels high and lower, on both screens, the pulse on and a family shown" {
    var z: ZoomRig = .{};
    try z.init(.{ .ra = 10, .rm = 503, .cm = 33, .noise = 1.2 }, true);
    defer z.rig.deinit();
    const p = &z.rig.patch;
    p.setOn(true);
    _ = z.rig.take();
    z.rig.feed(1.0);
    for ([_]Screen{ .sealing, .steps }) |screen| {
        p.setView(screen);
        for ([_]u32{ 240, 150, 100, 40, 1 }) |h| {
            for ([_]u32{ 1400, 300 }) |w| testing.allocator.free(try z.rig.drawAt(w, h));
        }
    }
}

/// A press at the middle of `box` in a frame of `w` by `h`, then one more frame of it.
fn pressAt(rig: *TestRig, which: *const Box, w: u32, h: u32) !void {
    testing.allocator.free(try rig.drawAt(w, h));
    const box = which.*;
    var in: Input = .{};
    in.clicks = 1;
    rig.patch.input(&in, box[0] + box[2] / 2, box[1] + box[3] / 2);
    testing.allocator.free(try rig.drawAt(w, h));
}

test "a pending change of the amplifier is on the screen before it can be sent: the section left to fold itself, folded or open, at 1400 x 1100 with the values open and in lower windows; Enter sends nothing that was not drawn" {
    var z: ZoomRig = .{};
    try z.init(.{ .ra = 10, .rm = 503, .cm = 33, .noise = 1.2 }, true);
    defer z.rig.deinit();
    const p = &z.rig.patch;
    var amp: AmpRig = .{ .follow = true };
    amp.init();
    amp.step(p);
    const sizes = [_][2]u32{ .{ 1400, 1100 }, .{ 1400, 1000 }, .{ 1400, 900 }, .{ 1400, 870 }, .{ 1400, 800 }, .{ 1200, 760 }, .{ 1000, 700 } };
    var sets: usize = 0;
    for ([_]Screen{ .sealing, .steps }) |screen| {
        for ([_]Fold{ .auto, .closed, .open }) |fold| {
            for ([_]Fold{ .open, .auto }) |values| {
                for (sizes) |size| {
                    p.setView(screen);
                    p.ampDiscard();
                    p.amp_in_use = false;
                    p.amp_fold = fold;
                    p.values_fold = values;
                    p.cell_fold = .auto;
                    const w = size[0];
                    const h = size[1];
                    const bottom: f32 = @floatFromInt(h);
                    testing.allocator.free(try z.rig.drawAt(w, h));
                    // Typed where the holding's value is drawn: a click on it, -7, Enter.
                    if (p.amp_shown and p.amp_value_box[2] > 0 and p.amp_value_box[1] + p.amp_value_box[3] <= bottom) {
                        try pressAt(&z.rig, &p.amp_value_box, w, h);
                        try testing.expect(p.amp_typing);
                        var in: Input = .{};
                        @memcpy(in.text[0..2], "-7");
                        in.text_len = 2;
                        in.keys[0] = .{ .named = .enter };
                        in.num_keys = 1;
                        p.takeAmpKeys(&in);
                        try testing.expectEqual(mc.Setting{ .holding_mv = -7 }, p.amp_pending.?);
                        // Enter before a frame has drawn it: nothing is sent.
                        ampKey(p, .enter);
                        try testing.expectEqual(sets, amp.fake.sets);
                        try testing.expect(p.amp_pending != null);
                        const text = try z.rig.drawAt(w, h);
                        defer testing.allocator.free(text);
                        testing.expect(p.amp_pending_drawn != null) catch |e| {
                            std.debug.print("typed, {t}, amp {t}, values {t}, {d} x {d}: the pending line was not drawn\n", .{ screen, fold, values, w, h });
                            return e;
                        };
                        try TestRig.expectSays(text, "will be -7 mV");
                        try testing.expect(p.amp_apply_box[2] > 0 and p.amp_apply_box[1] + p.amp_apply_box[3] <= bottom);
                        ampKey(p, .enter);
                        sets += 1;
                        try testing.expectEqual(sets, amp.fake.sets);
                        // (The imitated amplifier keeps the first 64 sets' commands.)
                        if (sets <= 64) try testing.expectEqualStrings("<I1A-196>", amp.fake.setCommand(sets - 1));
                        // After the set the section is still there, with what came of it.
                        const after = try z.rig.drawAt(w, h);
                        defer testing.allocator.free(after);
                        try TestRig.expectSays(after, "set: holding 0 mV -> -7 mV");
                        if (fold == .auto) try testing.expect(p.amp_shown);
                        amp.fake.setInt("<I1A?>", dimna.multiclamp_fake.FakeAmp.holdingCode(0));
                        amp.step(p);
                        p.ampDiscard();
                        p.amp_in_use = false;
                    }
                    // Pending without a press in the section, as a segments protocol's
                    // holding is offered: drawn in the next frame, folded or not.
                    p.ampPend(.{ .holding_mv = -70 });
                    ampKey(p, .enter);
                    try testing.expectEqual(sets, amp.fake.sets);
                    const text = try z.rig.drawAt(w, h);
                    defer testing.allocator.free(text);
                    testing.expect(p.amp_pending_drawn != null) catch |e| {
                        std.debug.print("offered, {t}, amp {t}, values {t}, {d} x {d}: the pending line was not drawn\n", .{ screen, fold, values, w, h });
                        return e;
                    };
                    try TestRig.expectSays(text, "will be -70 mV");
                    try testing.expect(p.amp_apply_box[2] > 0 and p.amp_apply_box[1] + p.amp_apply_box[3] <= bottom);
                    // Nothing of the column under the window's edge (but for values
                    // opened by hand, which never give way: in a low window they run
                    // under it, pending or not).
                    if (values == .auto) testing.expect(p.column_end <= bottom) catch |e| {
                        std.debug.print("{t}, amp {t}, values {t}, {d} x {d}: column ends at {d}, level {d}, shown {}\n{s}\n", .{ screen, fold, values, w, h, p.column_end, p.auto_level, p.amp_shown, text });
                        return e;
                    };
                    try pressAt(&z.rig, &p.amp_apply_box, w, h);
                    sets += 1;
                    try testing.expectEqual(sets, amp.fake.sets);
                    try testing.expectEqualStrings("set: holding 0 mV -> -70 mV", p.amp_message_buf[0..p.amp_message_len]);
                    amp.fake.setInt("<I1A?>", dimna.multiclamp_fake.FakeAmp.holdingCode(0));
                    amp.step(p);
                }
            }
        }
    }
    // A window too low for even the folded line: never drawn, and Enter sends nothing.
    p.ampDiscard();
    p.amp_fold = .auto;
    p.setView(.sealing);
    p.ampPend(.{ .holding_mv = -20 });
    for (0..3) |_| {
        testing.allocator.free(try z.rig.drawAt(1000, 160));
        try testing.expect(p.amp_pending_drawn == null);
        ampKey(p, .enter);
    }
    try testing.expectEqual(sets, amp.fake.sets);
    try testing.expectEqual(mc.Setting{ .holding_mv = -20 }, p.amp_pending.?);
    try testing.expectEqual(sets, amp.fake.not_questions);
}

test "the column with the amplifier: at 1400 x 870 and at 1000 x 700 nothing is under the window's edge, answering, warned of, in current clamp or silent, folded, open or left to itself; its settings give way first and its line stays" {
    var z: ZoomRig = .{};
    try z.init(.{ .ra = 10, .rm = 503, .cm = 33, .noise = 1.2 }, true);
    defer z.rig.deinit();
    const p = &z.rig.patch;
    var amp: AmpRig = .{};
    amp.init();
    amp.step(p);
    for ([_]u8{ 0, 1, 2, 3 }) |state| {
        if (state == 1) {
            amp.fake.setInt("<O1P?>", 1);
            amp.fake.setInt("<I1G?>", 2);
            amp.step(p);
        }
        if (state == 2) {
            amp.fake.setInt("<M1C?>", 1);
            amp.step(p);
            amp.step(p);
        }
        if (state == 3) {
            amp.fake.present = false;
            amp.step(p);
        }
        for ([_]Fold{ .auto, .closed, .open }) |fold| {
            p.amp_fold = fold;
            for ([_]Screen{ .steps, .sealing }) |screen| {
                p.setView(screen);
                for ([_][2]u32{ .{ 1400, 870 }, .{ 1000, 700 } }) |size| {
                    const text = try z.rig.drawAt(size[0], size[1]);
                    defer testing.allocator.free(text);
                    // Open by hand it is as long as it is: what else can fold has.
                    if (fold != .open) {
                        testing.expect(p.column_end <= @as(f32, @floatFromInt(size[1]))) catch |e| {
                            std.debug.print("state {d}, {t}, {t}, {d} x {d}: the column ends at {d}\n", .{ state, fold, screen, size[0], size[1], p.column_end });
                            return e;
                        };
                        for (0..z.rig.quads) |q| {
                            for (z.rig.vertices[q * 6 ..][0..6]) |v| try testing.expect(v.pos[1] <= @as(f32, @floatFromInt(size[1])) + 0.5 and v.pos[0] <= @as(f32, @floatFromInt(size[0])) + 0.5);
                        }
                    }
                    try TestRig.expectSays(text, "Amplifier");
                    try TestRig.expectSays(text, "Protocol");
                    try TestRig.expectSays(text, "Run");
                    // (In the narrow column the line wraps beside the heading.)
                    if (state == 3) {
                        try testing.expect(TestRig.says(text, "amplifier not answering since 14:16:08") or (TestRig.says(text, "amplifier not") and TestRig.says(text, "14:16:08")));
                    } else if (state == 2) {
                        try testing.expect(TestRig.says(text, "IC \u{B7} 500 M?") or (TestRig.has(text, "IC \u{B7}") and TestRig.has(text, "500 M? \u{B7}")) or TestRig.says(text, "IC   current clamp"));
                    } else try testing.expect(TestRig.says(text, "VC \u{B7} 500 M?") or (TestRig.has(text, "VC \u{B7}") and TestRig.has(text, "500 M? \u{B7}")) or TestRig.says(text, "the rest folded: no room"));
                    // Broken over rows only between its parts: never "hold" without its value.
                    try testing.expect(!TestRig.has(text, "hold"));
                    // Said in full, or where there is no room at all, that they differ.
                    if (state == 1 or state == 2) try testing.expect(TestRig.says(text, "config says") or TestRig.says(text, "config, amplifier scales"));
                    if (state == 2 and screen == .steps) try testing.expect(TestRig.says(text, "the amplifier is in current clamp (IC)") or TestRig.says(text, "amplifier not in voltage"));
                    if (state == 1 and fold != .open) try TestRig.expectSays(text, "config says 2000 pA/V for Im1");
                }
            }
        }
    }
}

test "frames of the Amplifier section, written out when DIMNA_PATCH_AMP_OUT names a file: folded, open, no amplifier, a scale that differs, current clamp before a protocol in mV, and not answering" {
    const path = std.c.getenv("DIMNA_PATCH_AMP_OUT") orelse return;
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var z: ZoomRig = .{};
    try z.init(.{ .ra = 10, .rm = 503, .cm = 33, .noise = 1.2 }, true);
    defer z.rig.deinit();
    const p = &z.rig.patch;
    p.setView(.sealing);
    try frameSized(&out.writer, &z.rig, "1-no-amplifier", 1400, 870);
    var amp: AmpRig = .{};
    amp.init();
    amp.step(p);
    p.amp_fold = .closed;
    try frameSized(&out.writer, &z.rig, "2-folded", 1400, 870);
    try frameSized(&out.writer, &z.rig, "2-folded-small", 1000, 700);
    p.amp_fold = .open;
    try frameSized(&out.writer, &z.rig, "3-open", 1400, 870);
    try frameSized(&out.writer, &z.rig, "3-open-small", 1000, 700);
    p.amp_fold = .auto;
    try frameSized(&out.writer, &z.rig, "4-auto", 1400, 870);
    p.setView(.steps);
    try frameSized(&out.writer, &z.rig, "4-auto-steps", 1400, 870);
    try frameSized(&out.writer, &z.rig, "4-auto-steps-small", 1000, 700);
    amp.fake.setInt("<O1P?>", 1);
    amp.fake.setInt("<I1G?>", 2);
    amp.step(p);
    p.setView(.sealing);
    p.amp_fold = .closed;
    try frameSized(&out.writer, &z.rig, "5-mismatch-folded", 1400, 870);
    p.amp_fold = .open;
    try frameSized(&out.writer, &z.rig, "5-mismatch-open", 1400, 870);
    try frameSized(&out.writer, &z.rig, "5-mismatch-open-small", 1000, 700);
    amp.fake.setInt("<O1P?>", 0);
    amp.fake.setInt("<I1G?>", 1);
    amp.fake.setInt("<M1C?>", 1);
    amp.step(p);
    amp.step(p);
    try frameSized(&out.writer, &z.rig, "6-current-clamp-open", 1400, 870);
    p.amp_fold = .auto;
    p.setView(.steps);
    try frameSized(&out.writer, &z.rig, "6-current-clamp-steps", 1400, 870);
    amp.fake.present = false;
    amp.step(p);
    p.setView(.sealing);
    try frameSized(&out.writer, &z.rig, "7-not-answering", 1400, 870);
    // Answering again, in voltage clamp, the scales followed: a change pending, at both
    // sizes and on both screens.
    amp.fake.present = true;
    amp.fake.setInt("<M1C?>", 0);
    amp.clock.now_ns += 3 * std.time.ns_per_s;
    amp.follow = true;
    amp.step(p);
    amp.step(p);
    p.amp_fold = .open;
    p.ampStep(.filter, -1, false);
    p.ampStep(.filter, -1, false);
    try frameSized(&out.writer, &z.rig, "8-pending", 1400, 870);
    try frameSized(&out.writer, &z.rig, "8-pending-small", 1000, 700);
    p.setView(.steps);
    try frameSized(&out.writer, &z.rig, "8-pending-steps", 1400, 870);
    try frameSized(&out.writer, &z.rig, "8-pending-steps-small", 1000, 700);
    p.setView(.sealing);
    p.ampApply();
    amp.show(p);
    try frameSized(&out.writer, &z.rig, "9-set", 1400, 870);
    // Refused: the pulse in current clamp, and Run.
    amp.fake.setInt("<M1C?>", 1);
    p.setOn(true);
    p.runProtocol();
    z.rig.takeProtocol();
    amp.step(p);
    amp.step(p);
    try frameSized(&out.writer, &z.rig, "10-refused", 1400, 870);
    try frameSized(&out.writer, &z.rig, "10-refused-small", 1000, 700);
    p.setView(.steps);
    try frameSized(&out.writer, &z.rig, "10-refused-steps", 1400, 870);
    try frameSized(&out.writer, &z.rig, "10-refused-steps-small", 1000, 700);
    const file = try std.Io.Dir.cwd().createFile(testing.io, std.mem.span(path), .{});
    defer file.close(testing.io);
    try file.writeStreamingAll(testing.io, out.written());
}

test "the holding current over the panels: before the pulse's step with the pulse on, the mean of the last half second with nothing playing (hum of 50 or 60 Hz adds nothing), before each sweep's step in a protocol; the figure does not flicker" {
    var rig: TestRig = undefined;
    try rig.init();
    defer rig.deinit();
    const p = &rig.patch;
    rig.cell = .{ .rm = 500, .noise = 3 };
    rig.rest_pa = -37.45;
    rig.hum_pa = 25;
    // The pulse on: the current before its step, as the resistance is measured on it.
    rig.feed(1.2);
    try testing.expectEqual(HoldSource.pulse, p.hold.?.source);
    try testing.expectApproxEqAbs(-37.45, p.hold.?.pa, 1.5);
    var text = try rig.draw();
    try TestRig.expectHas(text, "holding current");
    try TestRig.expectHas(text, "before the pulse's step, 25 pulses");
    try TestRig.expectHas(text, "holding potential");
    try TestRig.expectHas(text, "not known");
    testing.allocator.free(text);

    // Off: the mean of every sample of the last half second, a whole number of cycles
    // of 50 Hz and of 60 Hz, so that the hum (25 pA) adds nothing to it.
    p.setOn(false);
    _ = rig.take();
    for ([_]f64{ 60, 50 }) |hz| {
        rig.hum_hz = hz;
        rig.feed(1.0);
        const h = p.hold.?;
        try testing.expectEqual(HoldSource.rest, h.source);
        try testing.expectEqual(rest_blocks, h.of);
        try testing.expectApproxEqAbs(-37.45, h.pa, 0.15);
    }
    // At the edge between -37.4 and -37.5 the figure stays one of them, frame after
    // frame, while the mean is taken five times a second.
    var first: ?f64 = null;
    var updates: usize = 0;
    var last_total = p.rest.total;
    for (0..15) |_| {
        rig.feed(0.1);
        if (p.rest.total != last_total) updates += 1;
        last_total = p.rest.total;
        testing.allocator.free(try rig.draw());
        if (first == null) first = p.hold_drawn.? else try testing.expectEqual(first.?, p.hold_drawn.?);
    }
    try testing.expect(updates >= 14);
    // A change of the current is shown within the half second; from 100 pA, to 1 pA.
    rig.rest_pa = -80;
    rig.feed(0.6);
    text = try rig.draw();
    try testing.expectApproxEqAbs(-80, p.hold_drawn.?, 0.11);
    try TestRig.expectHas(text, "mean of the last 0.5 s");
    testing.allocator.free(text);
    rig.rest_pa = -1234.4;
    rig.feed(0.6);
    text = try rig.draw();
    try TestRig.expectHas(text, "-1234");
    try testing.expect(!TestRig.says(text, "-1234.4"));
    testing.allocator.free(text);

    // A protocol: each sweep's current before its step (its second half), sweep by
    // sweep; the steps themselves are never in it.
    rig.hum_pa = 0;
    rig.rest_pa = -37.45;
    rig.feed(0.6);
    try rig.useProtocols(&.{.{ "iv-steps.toml", protocol.example }});
    p.runProtocol();
    rig.takeProtocol();
    var sweeps_seen: usize = 0;
    var last_of: ?usize = null;
    for (0..30) |_| {
        rig.feed(0.1);
        const h = p.hold.?;
        if (h.source != .sweep) continue;
        try testing.expectApproxEqAbs(-37.45, h.pa, 1.0);
        if (last_of == null or last_of.? != h.of) sweeps_seen += 1;
        last_of = h.of;
        try testing.expect(h.of < p.family.?.begun);
    }
    try testing.expect(sweeps_seen >= 5);
    text = try rig.draw();
    try TestRig.expectSays(text, "before the step of sweep");
    testing.allocator.free(text);
    // Over: at rest again, the last half second.
    rig.feed(4.0);
    try testing.expectEqual(protocol.State.completed, p.proto.state);
    rig.feed(0.8);
    try testing.expectEqual(HoldSource.rest, p.hold.?.source);
    try testing.expectApproxEqAbs(-37.45, p.hold.?.pa, 0.2);
}

/// Whether a text run of the band over the panels is exactly `string`.
fn bandHas(p: *const Patch, text: []const u8, string: []const u8) bool {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |l| {
        if (!std.mem.startsWith(u8, l, "text ")) continue;
        var words = std.mem.tokenizeScalar(u8, l, ' ');
        _ = words.next();
        const x = std.fmt.parseFloat(f32, words.next() orelse continue) catch continue;
        const y = std.fmt.parseFloat(f32, words.next() orelse continue) catch continue;
        if (!inBox(p.hold_box, .{ x, y + 1 })) continue;
        const q = std.mem.indexOfScalar(u8, l, '"') orelse continue;
        if (std.mem.eql(u8, l[q + 1 .. l.len - 1], string)) return true;
    }
    return false;
}

/// That the band's large number is wholly inside a window of `size`, under the two rows
/// along the top and left of the column.
fn expectHoldInWindow(p: *const Patch, size: [2]u32) !void {
    const w: f32 = @floatFromInt(size[0]);
    const h: f32 = @floatFromInt(size[1]);
    const b = p.hold_number_box;
    testing.expect(b[2] > 0 and b[3] > 0 and b[0] >= 0 and b[1] >= Patch.topHeight(16) and b[0] + b[2] <= @round(w * 0.66) and b[1] + b[3] <= h) catch |e| {
        std.debug.print("the holding current's figure at {any} in {d} x {d}\n", .{ b, size[0], size[1] });
        return e;
    };
    try testing.expect(p.hold_box[1] + p.hold_box[3] <= h);
}

test "the band's holding current with the pulse on does not flicker with the noise of its 25-pulse means (spread about a last digit, as on the rig), and a step of 20 pA shows within a second" {
    var rig: TestRig = undefined;
    try rig.init();
    defer rig.deinit();
    const p = &rig.patch;
    // Noise of 5 pA rms: the mean of 25 pulses' 100 samples before the step spreads
    // by about 0.1 pA, as on the rig. The current sits between two last digits.
    rig.cell = .{ .ra = 10, .rm = 503, .cm = 33, .noise = 5 };
    rig.rest_pa = -0.75;
    _ = rig.take();
    rig.feed(2.0);
    testing.allocator.free(try rig.draw());
    var means: [120]f64 = undefined;
    var moves: usize = 0;
    var last = p.hold_drawn.?;
    for (&means) |*m| {
        rig.feed(0.5);
        testing.allocator.free(try rig.draw());
        try testing.expectEqual(HoldSource.pulse, p.hold.?.source);
        m.* = p.hold.?.pa;
        if (p.hold_drawn.? != last) moves += 1;
        last = p.hold_drawn.?;
    }
    // The means did spread by about a last digit (so a figure that followed them would
    // move nearly every time), and the figure moved a few times in the minute at most.
    var sum: f64 = 0;
    for (means) |m| sum += m;
    const mean = sum / means.len;
    var sq: f64 = 0;
    for (means) |m| sq += (m - mean) * (m - mean);
    const sd = @sqrt(sq / (means.len - 1));
    try testing.expect(sd > 0.06 and sd < 0.2);
    testing.expect(moves <= 4) catch |e| {
        std.debug.print("the figure moved {d} times in a minute (means spread by {d:.3} pA)\n", .{ moves, sd });
        return e;
    };
    try testing.expect(@abs(last - mean) < 0.35);
    // A step of the holding current of 20 pA (10 mV on the model cell): within a second
    // the figure is at the new current, drawn as the window draws, ten times a second.
    rig.rest_pa = -0.75 + 20;
    for (0..10) |_| {
        rig.feed(0.1);
        testing.allocator.free(try rig.draw());
    }
    try testing.expectApproxEqAbs(-0.75 + 20, p.hold_drawn.?, 0.4);
    // The Cell's "holding current" is the band's figure, with the pulse on and off.
    for ([_]bool{ true, false }) |on| {
        if (!on) {
            p.setOn(false);
            _ = rig.take();
            rig.feed(1.0);
        }
        const text = try rig.draw();
        defer testing.allocator.free(text);
        try testing.expect(p.cell_shown and p.hold_text_len > 0);
        var nb: [40]u8 = undefined;
        const needle = try std.fmt.bufPrint(&nb, " \"{s}\"\n", .{p.hold_text_buf[0..p.hold_text_len]});
        try testing.expectEqual(2, std.mem.count(u8, text, needle));
    }
}

test "the band of the holding current and potential is in the window at 1400 x 870 and 1000 x 700, on both screens, with the pulse on or off, the Amplifier section folded, open or left to itself, and the Cell folded" {
    var z: ZoomRig = .{};
    try z.init(.{ .ra = 10, .rm = 503, .cm = 33, .noise = 1.2 }, true);
    defer z.rig.deinit();
    const p = &z.rig.patch;
    z.rig.rest_pa = -52.3;
    var amp: AmpRig = .{ .follow = true };
    amp.init();
    amp.fake.setInt("<I1A?>", dimna.multiclamp_fake.FakeAmp.holdingCode(-70));
    while (!p.amp.answering()) amp.step(p);
    for ([_]bool{ false, true }) |pulse| {
        if (pulse) {
            p.setOn(true);
            _ = z.rig.take().?;
        }
        z.rig.feed(1.2);
        try testing.expectEqual(@as(HoldSource, if (pulse) .pulse else .rest), p.hold.?.source);
        try testing.expectApproxEqAbs(-52.3, p.hold.?.pa, 0.5);
        for ([_]Fold{ .closed, .open, .auto }) |fold| {
            p.amp_fold = fold;
            for ([_]Fold{ .auto, .closed }) |cell_fold| {
                p.cell_fold = cell_fold;
                for ([_]Screen{ .sealing, .steps }) |screen| {
                    p.setView(screen);
                    for ([_][2]u32{ .{ 1400, 870 }, .{ 1000, 700 } }) |size| {
                        const text = try z.rig.drawAt(size[0], size[1]);
                        defer testing.allocator.free(text);
                        try expectHoldInWindow(p, size);
                        for ([_][]const u8{ "holding current", "holding potential", "-70", "pA", "mV" }) |string| {
                            testing.expect(bandHas(p, text, string)) catch |e| {
                                std.debug.print("the band has no \"{s}\" in:\n{s}\n", .{ string, text });
                                return e;
                            };
                        }
                        // The Protocol stays in the window as before.
                        try TestRig.expectSays(text, "Run");
                    }
                }
            }
        }
    }
    try testing.expectEqual(0, amp.fake.not_questions);
}

test "the holding potential beside it: the amplifier's, plainly not known without one or while it is silent; in current clamp the mean is the channel's, not a holding current; a meter away from the holding at rest is said" {
    var z: ZoomRig = .{};
    try z.init(.{ .ra = 10, .rm = 503, .cm = 33, .noise = 1.2 }, true);
    defer z.rig.deinit();
    const p = &z.rig.patch;
    p.setView(.sealing);
    z.rig.rest_pa = -20;
    z.rig.feed(1.0);
    // No [multiclamp] table: the current all the same, the potential not known.
    var text = try z.rig.draw();
    try TestRig.expectHas(text, "holding current");
    try TestRig.expectHas(text, "-20.0");
    try TestRig.expectHas(text, "not known");
    try TestRig.expectHas(text, "no amplifier is read: the config has no [multiclamp] table");
    testing.allocator.free(text);
    var amp: AmpRig = .{};
    amp.init();
    amp.fake.present = false;
    amp.step(p);
    text = try z.rig.draw();
    try TestRig.expectHas(text, "no amplifier was found");
    try TestRig.expectHas(text, "not known");
    testing.allocator.free(text);

    // Answering, in voltage clamp at -70 mV.
    amp.fake.present = true;
    amp.fake.setInt("<I1A?>", dimna.multiclamp_fake.FakeAmp.holdingCode(-70));
    amp.clock.now_ns += 3 * std.time.ns_per_s;
    while (!p.amp.answering()) amp.step(p);
    // The meter at the holding, nothing playing: nothing is said, however long.
    for (0..10) |_| {
        z.rig.feed(0.5);
        amp.step(p);
    }
    text = try z.rig.draw();
    try TestRig.expectHas(text, "-70");
    try TestRig.expectHas(text, "at the amplifier, pipette offset included");
    try testing.expect(!TestRig.has(text, "not known") and !TestRig.says(text, "not applied"));
    testing.allocator.free(text);
    // The holding does not reach the cell (the imitated amplifier's meters stay as at
    // 0 mV): said after three seconds at rest, not before.
    amp.fake.holding_dead = true;
    z.rig.feed(0.5);
    amp.step(p);
    text = try z.rig.draw();
    try testing.expect(!TestRig.says(text, "not applied"));
    testing.allocator.free(text);
    for (0..8) |_| {
        z.rig.feed(0.5);
        amp.step(p);
    }
    text = try z.rig.draw();
    try TestRig.expectHas(text, "but its meter reads -0.2 mV: the holding may not be applied");
    testing.allocator.free(text);
    // With the pulse on the meter moves with it: not looked at.
    p.setOn(true);
    _ = z.rig.take().?;
    for (0..8) |_| {
        z.rig.feed(0.5);
        amp.step(p);
    }
    text = try z.rig.draw();
    try testing.expect(!TestRig.says(text, "not applied"));
    testing.allocator.free(text);
    p.setOn(false);
    _ = z.rig.take().?;
    amp.fake.holding_dead = false;

    // Silent: the current still, the potential not known, and what it was.
    amp.fake.present = false;
    amp.step(p);
    z.rig.feed(1.0);
    text = try z.rig.draw();
    try TestRig.expectHas(text, "holding current");
    try TestRig.expectHas(text, "-20.0");
    try TestRig.expectHas(text, "not known");
    try TestRig.expectHas(text, "the amplifier is not answering (it was -70 mV)");
    testing.allocator.free(text);

    // Current clamp: the channel's mean in the primary output's units (membrane
    // potential, 100 mV/V: -20 pA by the config's 2000 pA/V is 10 mV at the ADC, -1.0 mV),
    // under what it is; no holding current is claimed.
    amp.fake.present = true;
    amp.fake.setInt("<M1C?>", 1);
    amp.clock.now_ns += 3 * std.time.ns_per_s;
    while (!p.amp.answering()) amp.step(p);
    amp.step(p);
    text = try z.rig.draw();
    try testing.expect(!bandHas(p, text, "holding current"));
    try TestRig.expectHas(text, "Im1 mean \u{B7} current clamp \u{B7} Membrane Potential");
    try TestRig.expectHas(text, "-1.0");
    try TestRig.expectHas(text, "mV");
    try TestRig.expectHas(text, "holding (current clamp)");
    testing.allocator.free(text);
    try testing.expectEqual(0, amp.fake.not_questions);
}

test "the family's levels as the potential the cell sees: the command and the holding together while the amplifier answers in voltage clamp; the command alone, said so, without it or when the holding changes in the run" {
    var rig: TestRig = undefined;
    try rig.init();
    defer rig.deinit();
    testing.allocator.free(rig.vertices);
    rig.vertices = try testing.allocator.alloc(font.Vertex, display_mod.patch_text_vertices);
    rig.cell = .{ .rm = 500, .noise = 1 };
    const p = &rig.patch;
    p.on = false;
    rig.step = 0;
    try rig.useProtocols(&.{.{ "iv-steps.toml", protocol.example }});

    // No amplifier: the command, as before, and said to be the command.
    rig.feed(0.3);
    p.runProtocol();
    rig.takeProtocol();
    rig.feed(6.0);
    try testing.expectEqual(protocol.State.completed, p.proto.state);
    try testing.expect(p.family_hold == .unknown and p.familyHoldingMv() == null);
    var text = try rig.draw();
    try TestRig.expectHas(text, "command, from the holding (the holding is not known)");
    try TestRig.expectSays(text, "sweep 11: +10 mV, ");
    try TestRig.expectHas(text, "cmd -10 mV");
    try TestRig.expectHas(text, "+10 mV");
    try TestRig.expectHas(text, "0 mV");
    try testing.expect(!TestRig.says(text, "at the cell -"));
    testing.allocator.free(text);

    // The amplifier at -70 mV in voltage clamp: the values say what they come to at
    // the cell, and are still the command (what the file holds, and what is edited).
    var amp: AmpRig = .{};
    amp.init();
    amp.fake.setInt("<I1A?>", dimna.multiclamp_fake.FakeAmp.holdingCode(-70));
    while (!p.amp.answering()) amp.step(p);
    text = try rig.draw();
    try TestRig.expectHas(text, "at the cell -80 mV to -60 mV (holding -70 mV)");
    try TestRig.expectHas(text, "-10 mV");
    testing.allocator.free(text);
    // Played from it: the levels are potentials at the cell, and labelled so.
    p.runProtocol();
    rig.takeProtocol();
    for (0..12) |_| {
        rig.feed(0.5);
        amp.step(p);
    }
    try testing.expectEqual(protocol.State.completed, p.proto.state);
    try testing.expectEqual(@as(?f64, -70), p.familyHoldingMv());
    text = try rig.draw();
    try TestRig.expectHas(text, "V at the cell (command + holding -70 mV)");
    try TestRig.expectSays(text, "sweep 11: -60 mV, ");
    try TestRig.expectHas(text, "-60 mV");
    try TestRig.expectHas(text, "-70 mV");
    try TestRig.expectHas(text, "V -80 mV");
    try testing.expect(!TestRig.has(text, "+10 mV"));
    testing.allocator.free(text);
    // , and . go through the sweeps: each its own potential.
    p.stepHighlight(-1);
    text = try rig.draw();
    try TestRig.expectSays(text, "sweep 10: -62 mV, ");
    testing.allocator.free(text);

    // The holding changed while a family played (as if at Commander): from then on
    // that family is shown as the command, and why.
    p.runProtocol();
    rig.takeProtocol();
    rig.feed(1.5);
    amp.step(p);
    amp.fake.setInt("<I1A?>", dimna.multiclamp_fake.FakeAmp.holdingCode(-80));
    for (0..10) |_| {
        rig.feed(0.5);
        amp.step(p);
    }
    try testing.expectEqual(protocol.State.completed, p.proto.state);
    try testing.expect(p.family_hold == .changed and p.familyHoldingMv() == null);
    text = try rig.draw();
    try TestRig.expectHas(text, "command, from the holding (it changed in the run: -70 to -80 mV)");
    try TestRig.expectSays(text, "sweep 11: +10 mV, ");
    try TestRig.expectHas(text, "cmd -10 mV");
    // The values as they would be played now.
    try TestRig.expectHas(text, "at the cell -90 mV to -70 mV (holding -80 mV)");
    testing.allocator.free(text);

    // A change well after a family is over is not put on it.
    p.runProtocol();
    rig.takeProtocol();
    for (0..12) |_| {
        rig.feed(0.5);
        amp.step(p);
    }
    try testing.expectEqual(@as(?f64, -80), p.familyHoldingMv());
    rig.feed(3.0);
    amp.fake.setInt("<I1A?>", dimna.multiclamp_fake.FakeAmp.holdingCode(-60));
    amp.step(p);
    rig.feed(0.5);
    amp.step(p);
    try testing.expectEqual(@as(?f64, -80), p.familyHoldingMv());

    // Set from the window 1.4 s after a family ended (as on the rig): read at once, and
    // after the end, so not put on the family, though within the 2.5 s of watching.
    p.amp_gate = &amp.poller;
    p.runProtocol();
    rig.takeProtocol();
    while (p.proto.state == .running or p.proto_waiting) {
        rig.feed(0.5);
        amp.step(p);
    }
    try testing.expectEqual(@as(?f64, -60), p.familyHoldingMv());
    rig.feed(@as(f64, @floatFromInt(p.proto.ended + 28_000 - rig.n)) / 20_000.0);
    amp.step(p);
    p.ampPend(.{ .holding_mv = -50 });
    testing.allocator.free(try rig.draw());
    ampKey(p, .enter);
    try testing.expectEqual(1, amp.fake.sets);
    for (0..4) |_| {
        rig.feed(0.25);
        amp.step(p);
    }
    try testing.expectEqual(@as(?f64, -60), p.familyHoldingMv());
    text = try rig.draw();
    try TestRig.expectHas(text, "V at the cell (command + holding -60 mV)");
    testing.allocator.free(text);

    // Changed at the amplifier between a read in the run and one 0.6 s after its end:
    // when is not known, and the panel says so.
    p.runProtocol();
    rig.takeProtocol();
    while (true) {
        rig.feed(0.25);
        if (p.proto.state != .running and !p.proto_waiting) break;
        amp.step(p);
    }
    amp.fake.setInt("<I1A?>", dimna.multiclamp_fake.FakeAmp.holdingCode(-40));
    rig.feed(@as(f64, @floatFromInt(p.proto.ended + 12_000 - rig.n)) / 20_000.0);
    amp.step(p);
    amp.step(p);
    try testing.expect(p.family_hold == .changed);
    try testing.expectApproxEqAbs(0.6, p.family_hold.changed.after_s, 0.01);
    p.setView(.steps);
    text = try rig.draw();
    try TestRig.expectHas(text, "command, from the holding (it changed in the run or in the 0.6 s after it: -50 to -40 mV)");
    testing.allocator.free(text);

    // The amplifier silent during a family: not known from then on.
    p.runProtocol();
    rig.takeProtocol();
    rig.feed(1.0);
    amp.step(p);
    amp.fake.present = false;
    amp.step(p);
    rig.feed(5.0);
    try testing.expect(p.family_hold == .lost);
    text = try rig.draw();
    try TestRig.expectHas(text, "command, from the holding (the amplifier went silent or left VC in the run)");
    testing.allocator.free(text);
    // The one set made from the window.
    try testing.expectEqual(1, amp.fake.not_questions);
}

/// A frame of `rig`'s display drawn with `face` (a real font, with its large and middle
/// figures) and composited as the windows draw it, written as `dir`/`name`-WxH.png.
fn holdPng(dir: []const u8, face: *const font.Font, rig: *TestRig, name: []const u8, w: u32, h: u32) !void {
    const gpa = testing.allocator;
    const shape = @import("shape.zig");
    const scheme = @import("scheme.zig");
    var batch: font.Batch = .{ .font = face, .vertices = rig.vertices };
    rig.patch.mouse = .{ -1, -1 };
    rig.patch.draw(&batch, w, h, &rig.notes, rig.n);
    rig.patch.drawStop(&batch, w);
    try testing.expect(batch.len + 6 <= rig.vertices.len);
    const rgb = try gpa.alloc(u8, @as(usize, w) * h * 3);
    defer gpa.free(rgb);
    const bg: [3]u8 = .{
        @intFromFloat(@round(theme.background[0] * 255)),
        @intFromFloat(@round(theme.background[1] * 255)),
        @intFromFloat(@round(theme.background[2] * 255)),
    };
    for (0..@as(usize, w) * h) |i| @memcpy(rgb[i * 3 ..][0..3], &bg);
    shape.composite(&batch, rgb, w, h);
    const png = try scheme.encodePng(gpa, rgb, w, h);
    defer gpa.free(png);
    var path_buf: [600]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}/{s}-{d}x{d}.png", .{ dir, name, w, h });
    const file = try std.Io.Dir.cwd().createFile(testing.io, path, .{});
    defer file.close(testing.io);
    try file.writeStreamingAll(testing.io, png);
}

// Pictures of the holding's band and the family's levels as the window draws them, with
// a real font (sans-serif at 14 px, its large figures at 35 and middle ones at 22, as
// the display has them): written when DIMNA_PATCH_HOLD_PNG names a folder.
test "pictures of the holding current and potential, and the family's levels, written as PNGs when DIMNA_PATCH_HOLD_PNG names a folder" {
    const dir = std.mem.span(std.c.getenv("DIMNA_PATCH_HOLD_PNG") orelse return error.SkipZigTest);
    const gpa = testing.allocator;
    var face = try font.Font.init(gpa, "sans-serif", 14);
    defer face.deinit(gpa);
    try face.addBig("sans-serif", 35);
    try face.addMid("sans-serif", 22);
    face.addMono("monospace") catch {};
    var rig: TestRig = undefined;
    try rig.init();
    defer rig.deinit();
    testing.allocator.free(rig.vertices);
    rig.vertices = try testing.allocator.alloc(font.Vertex, display_mod.patch_text_vertices);
    rig.cell = .{ .ra = 10, .rm = 503, .cm = 33, .noise = 1.2 };
    rig.rest_pa = -52.3;
    const p = &rig.patch;
    p.stage = .whole_cell;
    try rig.useProtocols(&.{.{ "iv-steps.toml", protocol.example }});
    // No amplifier read: the current, and the potential not known.
    rig.feed(1.2);
    try holdPng(dir, &face, &rig, "e-unknown-live-pulse-on", 1400, 870);
    p.runProtocol();
    rig.takeProtocol();
    rig.feed(6.0);
    try holdPng(dir, &face, &rig, "e-unknown-sweeps", 1400, 870);
    // The amplifier at -70 mV in voltage clamp.
    var amp: AmpRig = .{ .follow = true };
    amp.init();
    amp.fake.setInt("<I1A?>", dimna.multiclamp_fake.FakeAmp.holdingCode(-70));
    while (!p.amp.answering()) amp.step(p);
    p.setOn(true);
    _ = rig.take().?;
    rig.feed(1.2);
    amp.step(p);
    try holdPng(dir, &face, &rig, "a-live-pulse-on", 1400, 870);
    try holdPng(dir, &face, &rig, "a-live-pulse-on", 1000, 700);
    p.setOn(false);
    _ = rig.take().?;
    rig.feed(1.0);
    amp.step(p);
    try holdPng(dir, &face, &rig, "b-live-pulse-off", 1400, 870);
    p.amp_fold = .closed;
    try holdPng(dir, &face, &rig, "c-amp-folded", 1000, 700);
    p.amp_fold = .open;
    try holdPng(dir, &face, &rig, "c-amp-open", 1000, 700);
    p.amp_fold = .auto;
    // A family played from -70 mV.
    p.runProtocol();
    rig.takeProtocol();
    for (0..12) |_| {
        rig.feed(0.5);
        amp.step(p);
    }
    try holdPng(dir, &face, &rig, "d-sweeps-holding-70", 1400, 870);
    try holdPng(dir, &face, &rig, "d-sweeps-holding-70", 1000, 700);
    p.setView(.sealing);
    // The holding does not reach the cell (the meters stay as at 0 mV), at rest.
    amp.fake.holding_dead = true;
    for (0..8) |_| {
        rig.feed(0.5);
        amp.step(p);
    }
    try holdPng(dir, &face, &rig, "g-meter-not-at-holding", 1400, 870);
    amp.fake.holding_dead = false;
    // The holding changed in a family.
    p.runProtocol();
    rig.takeProtocol();
    rig.feed(1.5);
    amp.step(p);
    amp.fake.setInt("<I1A?>", dimna.multiclamp_fake.FakeAmp.holdingCode(-80));
    for (0..10) |_| {
        rig.feed(0.5);
        amp.step(p);
    }
    try holdPng(dir, &face, &rig, "h-sweeps-holding-changed", 1400, 870);
    // Current clamp.
    amp.fake.setInt("<M1C?>", 1);
    amp.step(p);
    amp.step(p);
    p.setView(.sealing);
    rig.feed(1.0);
    try holdPng(dir, &face, &rig, "f-current-clamp", 1400, 870);
    try holdPng(dir, &face, &rig, "f-current-clamp", 1000, 700);
    // Silent.
    amp.fake.present = false;
    amp.step(p);
    try holdPng(dir, &face, &rig, "i-amplifier-silent", 1400, 870);
}

// Pictures of what the rig's check of 2026-12-12 found and how it now is, with a real
// font: written when DIMNA_PATCH_HOLD_PNG names a folder.
test "pictures of the rig's findings, written as PNGs when DIMNA_PATCH_HOLD_PNG names a folder: a pending holding at 1400 x 1100 with the values open" {
    const dir = std.mem.span(std.c.getenv("DIMNA_PATCH_HOLD_PNG") orelse return error.SkipZigTest);
    const gpa = testing.allocator;
    var face = try font.Font.init(gpa, "sans-serif", 14);
    defer face.deinit(gpa);
    try face.addBig("sans-serif", 35);
    try face.addMid("sans-serif", 22);
    face.addMono("monospace") catch {};
    var rig: TestRig = undefined;
    try rig.init();
    defer rig.deinit();
    testing.allocator.free(rig.vertices);
    rig.vertices = try testing.allocator.alloc(font.Vertex, display_mod.patch_text_vertices);
    rig.cell = .{ .ra = 10, .rm = 503, .cm = 33, .noise = 1.2 };
    const p = &rig.patch;
    try rig.useProtocols(&.{.{ "iv-steps.toml", protocol.example }});
    var amp: AmpRig = .{ .follow = true };
    amp.init();
    while (!p.amp.answering()) amp.step(p);
    p.setOn(false);
    _ = rig.take();
    rig.feed(1.2);
    amp.step(p);
    // As on the rig: the values open, the Amplifier section left to fold itself; the
    // holding typed, -7 and Enter: pending, and drawn.
    p.values_fold = .open;
    try holdPng(dir, &face, &rig, "p1-before-typing", 1400, 1100);
    p.ampStartTyping();
    {
        var in: Input = .{};
        @memcpy(in.text[0..2], "-7");
        in.text_len = 2;
        p.takeAmpKeys(&in);
    }
    try holdPng(dir, &face, &rig, "p2-typing", 1400, 1100);
    ampKey(p, .enter);
    // Lower windows first (what the last frame drew is what Enter may send).
    try holdPng(dir, &face, &rig, "p3-pending-minus7", 1400, 860);
    try holdPng(dir, &face, &rig, "p3-pending-minus7", 1000, 700);
    try holdPng(dir, &face, &rig, "p3-pending-minus7", 1400, 1100);
    try testing.expect(p.amp_pending_drawn != null);
    ampKey(p, .enter);
    try testing.expectEqual(1, amp.fake.sets);
    amp.step(p);
    rig.feed(1.0);
    amp.step(p);
    try holdPng(dir, &face, &rig, "p4-after-set", 1400, 1100);
    // Folded by hand: the pending line under the heading.
    p.amp_fold = .closed;
    p.ampPend(.{ .holding_mv = -70 });
    try holdPng(dir, &face, &rig, "p5-folded-by-hand-pending", 1400, 1100);
    try holdPng(dir, &face, &rig, "p5-folded-by-hand-pending", 1000, 700);
    p.ampDiscard();
    p.amp_fold = .auto;
    p.values_fold = .auto;
    // The band with the pulse on, the means spreading by about a last digit: four
    // frames a few seconds apart show the same figure; the Cell says the same.
    rig.cell = .{ .ra = 10, .rm = 503, .cm = 33, .noise = 5 };
    rig.rest_pa = -0.75;
    p.setOn(true);
    _ = rig.take();
    rig.feed(3.0);
    for (0..4) |k| {
        for (0..6) |_| {
            rig.feed(0.5);
            testing.allocator.free(try rig.draw());
        }
        var name: [32]u8 = undefined;
        try holdPng(dir, &face, &rig, try std.fmt.bufPrint(&name, "b{d}-band-pulse-on", .{k + 1}), 1400, 870);
    }
    // The folded Amplifier line in the small window, kept whole by its parts.
    amp.fake.setInt("<I1A?>", dimna.multiclamp_fake.FakeAmp.holdingCode(-70));
    amp.step(p);
    amp.step(p);
    p.amp_fold = .closed;
    try holdPng(dir, &face, &rig, "w1-folded-line-small", 1000, 700);
    p.amp_fold = .auto;
    p.amp_in_use = false;
    // Current clamp: the command's caption.
    amp.fake.setInt("<M1C?>", 1);
    amp.step(p);
    amp.step(p);
    p.setOn(false);
    _ = rig.take();
    rig.feed(1.0);
    try holdPng(dir, &face, &rig, "c1-current-clamp-caption", 1400, 870);
    amp.fake.setInt("<M1C?>", 0);
    amp.step(p);
    amp.step(p);
    // The sweeps' current axis, at round values, for a family on a large current.
    rig.cell = .{ .ra = 10, .rm = 503, .cm = 33, .noise = 1.2 };
    rig.rest_pa = 1450;
    rig.feed(1.0);
    p.runProtocol();
    rig.takeProtocol();
    for (0..13) |_| {
        rig.feed(0.5);
        amp.step(p);
    }
    try holdPng(dir, &face, &rig, "x1-sweeps-axis-round", 1400, 870);
}

/// Segments protocols for the window's tests, on the tests' rig with a limit of 2500 mV
/// at 20 mV/V (50 mV either way of the holding; 800 ms that play). An I-V after a prepulse, shuffled; and
/// a recovery family, whose levels never change: no I-V.
const segments_iv =
    \\name = "IV after a prepulse, shuffled"
    \\kind = "segments"
    \\holding_mv = -70
    \\sweeps = 9
    \\interval_ms = 600
    \\order = "shuffled"
    \\seed = 3
    \\[[segment]]
    \\name = "baseline"
    \\level_mv = "hold"
    \\duration_ms = 30
    \\[[segment]]
    \\name = "prepulse"
    \\level_mv = -90
    \\duration_ms = 100
    \\[[segment]]
    \\name = "test"
    \\level_mv = -90
    \\level_step_mv = 5
    \\duration_ms = 150
    \\[[segment]]
    \\level_mv = "hold"
    \\duration_ms = 60
;
const segments_recovery =
    \\name = "recovery, log gaps"
    \\kind = "segments"
    \\holding_mv = -70
    \\interval_ms = 600
    \\[[segment]]
    \\name = "baseline"
    \\level_mv = "hold"
    \\duration_ms = 20
    \\[[segment]]
    \\name = "P1"
    \\level_mv = -50
    \\duration_ms = 60
    \\[[segment]]
    \\name = "gap"
    \\level_mv = "hold"
    \\duration_ms = { log_from = 2, log_to = 200, n = 6 }
    \\[[segment]]
    \\name = "P2"
    \\level_mv = -50
    \\duration_ms = 60
    \\[[segment]]
    \\level_mv = "hold"
    \\duration_ms = 30
;

test "a segments protocol in the window: refused while the amplifier's holding is not known; played from it when it is the file's; another holding said, offered at Apply, and played from only at a second Run; a family whose levels never change has no I-V" {
    var rig: TestRig = undefined;
    try rig.init();
    defer rig.deinit();
    rig.cell = .{ .rm = 500 };
    try rig.useProtocols(&.{ .{ "a-iv.toml", segments_iv }, .{ "b-recovery.toml", segments_recovery } });
    const p = &rig.patch;
    p.o.dac_limit_mv = 2500;
    rig.feed(0.3);
    // Listed by its name, with what it plays; no amplifier: Run is off, and says why.
    var text = try rig.draw();
    try TestRig.expectHas(text, "IV after a prepulse, shuffled");
    try TestRig.expectSays(text, "9 sweeps from -70 mV: test -90 to -50 mV, every 600 ms,");
    try TestRig.expectSays(text, "Run is off: this protocol's levels are potentials at the");
    testing.allocator.free(text);
    p.runProtocol();
    try testing.expect(p.takeProtocol() == null and !p.protocolRunning());

    // The amplifier at -60 mV: said, the file's -70 pending at Apply, nothing played.
    var amp: AmpRig = .{};
    amp.init();
    amp.fake.setInt("<I1A?>", dimna.multiclamp_fake.FakeAmp.holdingCode(-60));
    while (!p.amp.answering()) amp.step(p);
    try testing.expectEqual(-60, p.holdingNow().?);
    p.runProtocol();
    try testing.expect(p.takeProtocol() == null and !p.protocolRunning());
    try testing.expect(std.mem.indexOf(u8, p.proto_message.get(), "is written for a holding of -70 mV, and the amplifier holds -60 mV") != null);
    try testing.expect(std.mem.indexOf(u8, p.proto_message.get(), "Run again to play it from -60 mV") != null);
    try testing.expectEqual(mc.Setting{ .holding_mv = -70 }, p.amp_pending.?);
    // What Apply would set is on the screen, with the section left to fold itself and
    // the values open, in a tall window and a low one, before Apply can send it.
    p.values_fold = .open;
    for ([_][2]u32{ .{ 1400, 1100 }, .{ 1000, 700 } }) |size| {
        const t = try rig.drawAt(size[0], size[1]);
        defer testing.allocator.free(t);
        try TestRig.expectSays(t, "was -60 mV, will be -70 mV");
        try testing.expectEqual(mc.Setting{ .holding_mv = -70 }, p.amp_pending_drawn.?);
    }
    p.values_fold = .auto;
    // Run again, nothing changed: played from -60 mV, the levels as written.
    p.runProtocol();
    rig.takeProtocol();
    const req = rig.asked.?.run;
    try testing.expectEqual(-60, req.holding_mv.?);
    try testing.expectEqual(3, req.seed);
    try testing.expect(!req.edited);
    rig.feed(6.0);
    try testing.expect(p.family != null);
    const fam = &p.family.?;
    try testing.expect(fam.iv);
    // Its commands: the levels less -60 (the test from -30 to +10 mV).
    try testing.expectEqual([2]f64{ -30, 10 }, fam.command_range);
    var order: [9]u16 = undefined;
    for (fam.sweeps, &order) |sw, *o| o.* = sw.family;
    try testing.expect(!std.mem.eql(u16, &order, &.{ 0, 1, 2, 3, 4, 5, 6, 7, 8 }));
    p.setView(.steps);
    text = try rig.draw();
    try TestRig.expectSays(text, "(family ");
    testing.allocator.free(text);

    // The amplifier at -70: the recovery family is played at once, and has no I-V.
    amp.fake.setInt("<I1A?>", dimna.multiclamp_fake.FakeAmp.holdingCode(-70));
    for (0..4) |_| amp.step(p);
    rig.run.state = .completed;
    p.protocolStatus(&rig.run);
    p.chooseProtocol(1);
    p.runProtocol();
    rig.takeProtocol();
    try testing.expect(rig.asked.?.run.holding_mv.? == -70);
    rig.feed(4.0);
    try testing.expect(!p.family.?.iv and p.family.?.fit() == null);
    p.iv_fold = .open;
    text = try rig.draw();
    try TestRig.expectSays(text, "no I-V: no segment's level changes from sweep to sweep");
    try TestRig.expectSays(text, "2 to 200 ms (log)");
    testing.allocator.free(text);
}

// Pictures of segments families as the window draws them, with a real font: written
// when DIMNA_PATCH_HOLD_PNG names a folder.
test "pictures of segments families, the holding not the file's, and a refusal, written as PNGs when DIMNA_PATCH_HOLD_PNG names a folder" {
    const dir = std.mem.span(std.c.getenv("DIMNA_PATCH_HOLD_PNG") orelse return error.SkipZigTest);
    const gpa = testing.allocator;
    var face = try font.Font.init(gpa, "sans-serif", 14);
    defer face.deinit(gpa);
    try face.addBig("sans-serif", 35);
    try face.addMid("sans-serif", 22);
    face.addMono("monospace") catch {};
    var rig: TestRig = undefined;
    try rig.init();
    defer rig.deinit();
    testing.allocator.free(rig.vertices);
    rig.vertices = try testing.allocator.alloc(font.Vertex, display_mod.patch_text_vertices);
    rig.cell = .{ .ra = 10, .rm = 503, .cm = 33, .noise = 1.2 };
    const p = &rig.patch;
    p.stage = .whole_cell;
    try rig.useProtocols(&.{ .{ "a-iv.toml", segments_iv }, .{ "b-recovery.toml", segments_recovery } });
    p.o.dac_limit_mv = 2500;
    rig.feed(1.0);
    p.values_fold = .open;
    try holdPng(dir, &face, &rig, "s1-refused-holding-unknown", 1400, 870);
    var amp: AmpRig = .{};
    amp.init();
    amp.fake.setInt("<I1A?>", dimna.multiclamp_fake.FakeAmp.holdingCode(-60));
    while (!p.amp.answering()) amp.step(p);
    rig.feed(0.5);
    amp.step(p);
    p.runProtocol();
    try holdPng(dir, &face, &rig, "s2-holding-not-the-files", 1400, 870);
    p.ampApply();
    for (0..4) |_| amp.step(p);
    p.runProtocol();
    rig.takeProtocol();
    for (0..12) |_| {
        rig.feed(0.5);
        amp.step(p);
    }
    p.iv_fold = .open;
    try holdPng(dir, &face, &rig, "s3-segments-iv-shuffled-sweeps", 1400, 870);
    rig.run.state = .completed;
    p.protocolStatus(&rig.run);
    p.chooseProtocol(1);
    p.runProtocol();
    rig.takeProtocol();
    for (0..8) |_| {
        rig.feed(0.5);
        amp.step(p);
    }
    try holdPng(dir, &face, &rig, "s4-recovery-sweeps", 1400, 870);
    try holdPng(dir, &face, &rig, "s4-recovery-sweeps", 1000, 700);
}

test "Master-8: folded to the wired channel; open, its rows; a change pending under the heading, sent by Apply only once drawn" {
    var rig: TestRig = undefined;
    try rig.init();
    defer rig.deinit();
    var m8: m8_panel.Rig = .{};
    m8.init(m8_panel.rigConfig());
    defer m8.deinit();
    const p = &rig.patch;
    p.stim = m8.panel;
    var text = try rig.draw();
    // Folded by itself or open: the heading, and channel 1 to ADC 2 in either.
    try TestRig.expectSays(text, "Master-8");
    try TestRig.expectSays(text, "TRIG");
    try TestRig.expectSays(text, "ADC 2");
    testing.allocator.free(text);
    p.stim.fold = .open;
    text = try rig.draw();
    try TestRig.expectSays(text, "paradigm 1, read at 12:00:00");
    try TestRig.expectSays(text, "links 5 -> 6");
    try TestRig.expectHas(text, "read again");
    testing.allocator.free(text);
    // Channel 1's settings, and one step up of its duration.
    try rig.press(&p.stim.row_boxes[0]);
    try testing.expectEqual(@as(?u8, 1), p.stim.selected);
    try rig.press(&p.stim.step_boxes[0][1]);
    try testing.expectEqual(2 * std.time.ns_per_ms, p.stim.pending.?.ns);
    m8.fake.written_len = 0;
    // Folded, the pending line is still drawn, under the heading.
    p.stim.fold = .closed;
    text = try rig.draw();
    try TestRig.expectSays(text, "ch1 duration: was 1 ms, will be 2 ms");
    testing.allocator.free(text);
    // Drawn whole in the window: Apply sends it and reads it back. (Out of the window it
    // is not sent: master8_panel.zig's tests.)
    try testing.expect(p.stim.visible != null);
    try rig.press(&p.stim.apply_box);
    try testing.expectEqualStrings("H1EHXED12E3EH1E", m8.fake.writtenText());
    text = try rig.draw();
    defer testing.allocator.free(text);
    try TestRig.expectSays(text, "set: ch1 duration 1 ms -> 2 ms");
}

// Pictures of the Master-8's section as the window draws it, with a real font: written
// when DIMNA_PATCH_HOLD_PNG names a folder.
test "pictures of the Master-8's section, written as PNGs when DIMNA_PATCH_HOLD_PNG names a folder" {
    const dir = std.mem.span(std.c.getenv("DIMNA_PATCH_HOLD_PNG") orelse return error.SkipZigTest);
    const gpa = testing.allocator;
    var face = try font.Font.init(gpa, "sans-serif", 14);
    defer face.deinit(gpa);
    try face.addBig("sans-serif", 35);
    try face.addMid("sans-serif", 22);
    face.addMono("monospace") catch {};
    var rig: TestRig = undefined;
    try rig.init();
    defer rig.deinit();
    testing.allocator.free(rig.vertices);
    rig.vertices = try testing.allocator.alloc(font.Vertex, display_mod.patch_text_vertices);
    rig.cell = .{ .ra = 10, .rm = 503, .cm = 33, .noise = 1.2 };
    rig.rest_pa = -52.3;
    const p = &rig.patch;
    p.stage = .whole_cell;
    try rig.useProtocols(&.{.{ "iv-steps.toml", protocol.example }});
    var amp: AmpRig = .{ .follow = true };
    amp.init();
    amp.fake.setInt("<I1A?>", dimna.multiclamp_fake.FakeAmp.holdingCode(-70));
    while (!p.amp.answering()) amp.step(p);
    var m8: m8_panel.Rig = .{};
    m8.init(m8_panel.rigConfig());
    defer m8.deinit();
    p.stim = m8.panel;
    rig.feed(1.2);
    amp.step(p);
    try holdPng(dir, &face, &rig, "m8-a-auto", 1400, 870);
    try holdPng(dir, &face, &rig, "m8-a-auto", 1000, 700);
    p.stim.fold = .open;
    try holdPng(dir, &face, &rig, "m8-b-open", 1400, 870);
    try holdPng(dir, &face, &rig, "m8-b-open", 1000, 700);
    p.stim.selected = 1;
    p.stim.step(1, .duration, 1);
    try holdPng(dir, &face, &rig, "m8-c-pending", 1400, 870);
    try holdPng(dir, &face, &rig, "m8-c-pending", 1000, 700);
    try holdPng(dir, &face, &rig, "m8-c-pending", 930, 561);
    p.stim.fold = .closed;
    try holdPng(dir, &face, &rig, "m8-d-pending-folded", 1000, 700);
    p.stim.fold = .open;
    p.stim.visible = p.stim.pending;
    p.stim.apply();
    try holdPng(dir, &face, &rig, "m8-e-set", 1400, 870);
    // A family playing: channel 1 is wired, so it is not changed.
    p.runProtocol();
    rig.takeProtocol();
    rig.feed(1.0);
    amp.step(p);
    // (Drawn once first: the section learns from the draw that a protocol runs.)
    try holdPng(dir, &face, &rig, "m8-f-running", 1000, 700);
    p.stim.selected = 1;
    p.stim.step(1, .duration, 1);
    try holdPng(dir, &face, &rig, "m8-f-running-refused", 1400, 870);
    try holdPng(dir, &face, &rig, "m8-f-running-refused", 1000, 700);
    // Not answering.
    p.stim.snap.link = .lost;
    p.stim.snap.lost_at = "12:03:10".*;
    p.stim.message_len = 0;
    try holdPng(dir, &face, &rig, "m8-g-lost", 1000, 700);
}
