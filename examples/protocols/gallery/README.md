# Voltage clamp family gallery

Fourteen `kind = "segments"` protocols for isolating common currents in whole-cell voltage
clamp of neurones, in brain slice or culture, each with a `[hints]` table. To use one,
copy it into your protocols folder (`~/dimna-protocols/`, or the config's
`protocol_dir`) and change it there; the format is described in
[docs/ced1401.md](../../../docs/ced1401.md#segments-protocols-potentials-at-the-cell).

**These are scaffolds, not recipes.** Every potential, duration and concentration below is
a conventional starting point that an electrophysiologist is expected to change at the rig.
Where a number comes from a specific paper it is cited in the file and in the per-template
notes. Where it does not, it is listed under
[Values that are general practice, unreferenced](#values-that-are-general-practice-unreferenced).

## How to read the files

- **Potentials are nominal and absolute.** `level_mv` and `holding_mv` are the potentials
  the cell is commanded to, in mV. dimna subtracts the amplifier's holding at Run to get
  the command it plays. A protocol is not played while the amplifier's holding is not
  known; when it is not the file's `holding_mv`, Run says so and offers the file's at
  the Amplifier section's Apply, and a second Run plays it from the amplifier's holding.
- **No liquid-junction-potential correction is applied, anywhere.** The potentials in
  these files are what the amplifier commands, not what the membrane sees. With a typical
  gluconate- or methanesulfonate-based internal against ACSF the junction potential is
  of the order of 10 mV, with the real membrane potential more negative than the command,
  and it is not corrected here or at Run. Any V_half you fit from these families carries
  that offset. If you correct, correct consistently and say so in the methods; do not
  compare a corrected V_half with an uncorrected one.
- **Temperature is not in the file and changes everything.** T-type kinetics have a Q10
  above 2.5 (Coulter et al. 1989); the same is broadly true of the other gating rates
  here. Record the bath temperature with the data.
- **The holding potential is usually the isolation.** For `ca-hva-iv`, `ca-t-*` and
  `m-current-deactivation`, the choice of holding potential is what separates the current,
  more than any drug. If the amplifier is not actually at `holding_mv`, the family is a
  different experiment.
- **`[hints]` is documentation only.** dimna never acts on it. `block` marks
  non-selective agents explicitly; believe those marks.

## Templates

| File | Measures | Hold (mV) | Sweeps | Longest sweep | Interval |
|---|---|---|---|---|---|
| `ih-activation.toml` | I_h activation curve, from tails after hyperpolarising steps | -40 | 9 | 3700 ms | 6000 ms |
| `ia-activation.toml` | Total K+ current with I_A available (control half of a pair) | -70 | 11 | 700 ms | 2500 ms |
| `ia-activation-prepulse-inactivated.toml` | Same steps with I_A removed (subtraction half) | -70 | 11 | 760 ms | 2500 ms |
| `ia-steady-state-inactivation.toml` | I_A availability curve | -70 | 10 | 900 ms | 3000 ms |
| `ia-recovery-from-inactivation.toml` | I_A recovery at -90 mV, two pulses, growing gap | -70 | 16 | 752 ms | 3000 ms |
| `ca-hva-iv.toml` | High-voltage-activated (L-biased) Ca2+ I-V | -40 | 12 | 600 ms | 5000 ms |
| `ca-t-activation.toml` | T-type activation I-V, 5 mV steps | -100 | 15 | 600 ms | 5000 ms |
| `ca-t-steady-state-inactivation.toml` | T-type availability curve, 1 s conditioning | -100 | 13 | 1600 ms | 5000 ms |
| `ca-t-recovery.toml` | T-type recovery at -100 mV, two pulses, growing gap | -100 | 16 | 3670 ms | 5000 ms |
| `ca-t-deactivation.toml` | T-type deactivation time constants from tails | -100 | 8 | 470 ms | 3000 ms |
| `k-delayed-rectifier.toml` | Delayed rectifier activation, I_A removed by prepulse | -70 | 11 | 950 ms | 4000 ms |
| `m-current-deactivation.toml` | M-current deactivation relaxations | -25 | 6 | 2200 ms | 4000 ms |
| `general-iv.toml` | Survey I-V, -110 to +30 mV | -70 | 15 | 900 ms | 2500 ms |
| `passive-check.toml` | Input resistance, capacitance, access resistance | -70 | 5 (x3) | 500 ms | 1000 ms |

All fourteen are read by dimna and pass its limits at their own holding on a 1401 at
20 kHz with the default `wave_s = 4` (the longest sweep at most 3850 ms, `interval_ms` at
least the longest sweep plus 150 ms); `zig build test` checks this, and each has been
played against the simulated 1401 and amplifier. The limit that matters on a rig is the
command: how far a level is from the holding, at the DAC.

| Furthest level from the holding | Files | At 20 mV/V | At 100 mV/V |
|---|---|---|---|
| 10 mV | `passive-check` | `dac_limit_mv` 500 | 100 |
| 55 to 90 mV | `m-current-deactivation`, `ca-t-deactivation`, `ca-t-recovery`, `ca-t-steady-state-inactivation`, `ca-t-activation`, `ih-activation` | up to 4500 | up to 900 |
| 100 mV | `ca-hva-iv`, `general-iv` | 5000, the whole DAC: refused if the amplifier's holding reads a hundredth of a mV past the file's | 1000 |
| 110 to 120 mV | `ia-activation`, `ia-activation-prepulse-inactivated`, `ia-recovery-from-inactivation`, `ia-steady-state-inactivation`, `k-delayed-rectifier` | cannot be played: beyond the 1401's 5 V | 1200 |

`dac_limit_mv` (in `[ced1401]`) is yours to set for what your amplifier and cell should
ever be given; dimna never raises it. The command sensitivity is the MultiClamp's
external command setting, 20 or 100 mV/V.

---

## `ih-activation.toml` - I_h (HCN) activation and tail

Measures the voltage dependence of the hyperpolarisation-activated cation current. From a
holding of -40 mV, where I_h is almost fully deactivated, nine sweeps step from -50 to
-130 mV for 2.5 s, then to a fixed -70 mV tail for 800 ms. The activation curve is the
amplitude of the instantaneous jump at tail onset, which scales with the open fraction at
the end of the step at a fixed driving force; normalise to the largest jump and fit a
Boltzmann. The step range brackets the published activation range: in thalamocortical relay
neurones the curve spanned -60 to -90 mV with half-activation at -75 mV (McCormick & Pape
1990). The 800 ms tail is set by deactivation kinetics in the same study, about 1000 ms at
-80 mV and 347 ms at -55 mV, so the jump is resolvable and the decay is visible.

**What the 2.5 s step loses, explicitly.** I_h activation time constants exceed 1-2 s near
threshold and fall to about 229 ms at -95 mV (McCormick & Pape 1990). The strongly
hyperpolarised sweeps reach steady state; the sweeps between -50 and -75 mV do not. The
normalised curve is therefore compressed at its foot, and the fitted V_half comes out more
negative, with a steeper slope, than the true steady-state value. The format's 3.8 s
ceiling makes the honest 5-10 s step impossible, so the fit is a protocol-specific
comparison between cells and conditions, not an absolute V_half. The error is larger for
slow HCN isoforms (HCN1 is fastest, HCN4 slowest; Biel et al. 2009) and at room
temperature.

**Commonly goes wrong.** cAMP shifts HCN activation positive (Biel et al. 2009), so
pipette nucleotides, neuromodulator tone and dialysis time all move V_half - a cell
recorded for 30 minutes is not the cell you patched. ZD7288 block is effectively
irreversible (Harris & Constanti 1995), so the subtraction control is one-way: run control
first. Ba2+ at the concentrations used to remove Kir produces a steady inward current and
reduces the instantaneous currents even though it spares I_h (McCormick & Pape 1990), so
the leak and the instantaneous jump both change when it goes in. Steps to -130 mV stress
the seal. Space clamp: a dendritic I_h population is not clamped from the soma
(Bar-Yehuda & Korngreen 2008; Williams & Mitchell 2008), so the somatic activation curve
is a mixture over an unknown voltage profile.

**Pharmacology.** ZD7288 10-100 uM (half-maximal near 2 uM, full block at 50 uM after
10-15 min, irreversible; Harris & Constanti 1995; originally characterised on cardiac I_f
by BoSmith et al. 1993; voltage-independent block of CA1 I_h over 1-1000 uM, Gasparini &
DiFrancesco 1997). External Cs+ 1-5 mM (1-2 mM abolished I_h in McCormick & Pape 1990;
3-5 mM in Harris & Constanti 1995) - marked non-selective, since Cs+ also blocks inward
rectifiers. Ba2+ 0.3-2 mM to remove Kir (0.3-0.5 mM weakly suppressive on I_h, McCormick &
Pape 1990; 2 mM used with Co2+ and TTX in entorhinal layer II, Dickson et al. 2000). TTX
0.5-1 uM, and Co2+ 2 mM or Cd2+ 100-200 uM for Ca2+ and Ca2+-activated currents.

---

## `ia-activation.toml` and `ia-activation-prepulse-inactivated.toml` - A-type K+ by subtraction

A matched pair. Both hold at -70 mV, condition at -100 mV for 300 ms, and step from -60 to
+40 mV in 10 mV increments for 150 ms. The second inserts 60 ms at -20 mV between the
conditioning step and the test step. Subtracting the second family from the first, trace by
trace, gives I_A; the peak of the difference current, converted to conductance and
normalised, gives the activation curve for a Boltzmann fit.

**Why these numbers.** The separation rests entirely on a difference in inactivation rate:
I_A inactivates with a time constant of about 7 ms, while I_K inactivates bi-exponentially
with time constants near 460 ms and 4.2 s, in nucleated patches from rat layer 5 pyramidal
neurones at 22-25 C (Bekkers 2000). A 60 ms step at -20 mV is therefore roughly eight I_A
time constants but only about an eighth of the fast I_K time constant. 150 ms of test step
is long enough to show both the transient and the sustained current. Reported Boltzmann
parameters for comparison: peak activation V_half -18.8 mV with k 16.6 mV (Bekkers 2000),
against an I_A activation midpoint near -44 mV in dissociated mouse tuberomammillary
neurones (Jackson & Bean 2007) - the spread between preparations is larger than any
measurement error.

**Commonly goes wrong.** The subtraction is approximate and the two errors run opposite
ways. The conditioning step costs roughly 10-15 percent of the fast-inactivating component
of I_K (arithmetic from the Bekkers time constant, not a measured figure), which inflates
the subtracted I_A; and the delayed rectifier activated during the -20 mV step has not
decayed when the test begins, so there is a pedestal and I_A must be measured above the
local pre-step baseline, not above zero. A current with inactivation slower than I_A but
faster than I_K - the Kv1-based, alpha-dendrotoxin-sensitive D-type current (Metz et al.
2007) - is partly removed by the conditioning step and contaminates the difference; a
difference current decaying much slower than about 10 ms is a warning. Space clamp is the
dominant error in intact neurones: I_A is densest in distal CA1 dendrites (Hoffman et al.
1997), which the somatic electrode does not control, so parameters belong in nucleated or
outside-out patches or dissociated cells (Bar-Yehuda & Korngreen 2008; Williams & Mitchell
2008). Run the two families interleaved, not sequentially.

**Pharmacology.** 4-AP 3-5 mM (IC50 about 1 mM for peak step-evoked I_A, Jackson & Bean
2007; 5 mM defined I_A in Bekkers 2000), marked non-selective - and worse, during slow
depolarising ramps 4-AP *enhances* subthreshold I_A more than 15-fold rather than blocking
it, because it binds closed channels and must unbind before they can inactivate (Jackson &
Bean 2007). It is safe on step protocols and misleading on anything ramp-like. At low
concentrations 4-AP hits the D-type current instead. TEA 10-30 mM for the delayed rectifier
(Bekkers 2000), marked non-selective: it blocks the M-current at 0.7-1.4 mM (Shah et al.
2002). TTX 0.5-1 uM; Cd2+ 100-200 uM for Ca2+ and Ca2+-activated K+ currents (200 uM
blocks all three neuronal Ca2+ components, Fox et al. 1987).

---

## `ia-steady-state-inactivation.toml` - A-type K+ availability

Ten sweeps condition for 500 ms from -110 to -20 mV, then test at a fixed +40 mV for
150 ms. The peak transient during the test, normalised to the largest, fits
`h = 1/(1 + exp((V - V_half)/k))`. The conditioning range brackets published midpoints:
V_half -81.6 mV with k -6.7 mV in layer 5 nucleated patches (Bekkers 2000), and an
inactivation midpoint near -85 mV in tuberomammillary neurones (Jackson & Bean 2007). The
+40 mV test is well above the activation range so the peak is maximal and the same in every
sweep except for availability.

**Commonly goes wrong.** 500 ms is a compromise: long enough for I_A inactivation to
settle, but it also starts the slow inactivation of the delayed rectifier (Bekkers 2000),
so the sustained current used as a baseline differs between the hyperpolarised and
depolarised ends of the conditioning range. Kv4 channels inactivate from closed states and
their apparent V_half depends on conditioning duration and on auxiliary subunits - KChIPs,
DPP6/DPP10 - which shift both availability and recovery (Jerng et al. 2004; Birnbaum et al.
2004), so a V_half from a dissociated cell and one from a slice are not the same
measurement. Space clamp flattens the slope factor, because dendritic channels are
conditioned by their local potential rather than the command. Rundown masquerades as
voltage dependence in any monotonic family: re-run the most hyperpolarised sweep at the end
and discard the family if the peak has dropped more than about 10 percent. TTX is not
optional - the conditioning range is exactly where Na+ channels recover, so without it an
escaped spike appears at one end of the range and not the other, which looks like an
availability curve.

---

## `ia-recovery-from-inactivation.toml` - A-type K+ recovery

Sixteen sweeps: 100 ms at +40 mV to inactivate I_A and set the reference peak, a gap at
-90 mV growing from 2 ms to 302 ms in 20 ms increments, then an identical 100 ms pulse at
+40 mV. Plot the P2/P1 peak ratio against gap duration and fit an exponential. Recovery of
I_A was mono-exponential and strongly voltage dependent in layer 5 nucleated patches
(Bekkers 2000), so the time constant belongs to -90 mV and to nothing else. The protocol
also discriminates channel families for free: Kv4-based I_A recovers in tens of
milliseconds, whereas the Kv1-based D-type current takes tens of seconds (Storm 1988) and
will stay inactivated throughout.

**Commonly goes wrong.** The gaps are linearly spaced, which is the wrong sampling for a
time constant - see [What the format does not
express](#what-the-format-does-not-express). With a tau of a few tens of ms only the first
two or three sweeps sample the rising phase. Run a second family with a short increment
(2 ms start, 5 ms step) and fit the two together. Verify P1 inactivates I_A completely.
Normalising to P1 within each sweep removes most rundown, which is why the ratio and not
the P2 amplitude is the measurement. Because P1 and P2 amplitudes differ by construction,
series-resistance error does not cancel exactly and slightly compresses the ratio at short
gaps.

---

## `ca-hva-iv.toml` - HVA / L-type Ca2+ I-V from a depolarised holding

Twelve sweeps step from -50 to +60 mV for 200 ms from a -40 mV holding. The isolation is
the holding potential, not a drug: T-type inactivation is complete at holdings positive to
about -60 mV, while L is completely reprimed at -60 mV and can be isolated by holding at
-40 mV to inactivate the other components; N-type inactivation is removed only over the
broad range -40 to -110 mV, so N is reduced but not abolished (Fox et al. 1987). What
remains is L plus reduced N plus P/Q and R, and the dihydropyridine-sensitive part is L.
200 ms is enough because L shows little inactivation over that time (Fox et al. 1987).
Analyse peak and late (180-200 ms) current against test potential; fit the I-V with a
Boltzmann times a driving-force term rather than normalising raw current, because the
reversal potential is far positive and the I-V is strongly curved.

**Commonly goes wrong.** Rundown dominates. The family takes a minute at 5 s intervals, and
Ca2+ conductance declines markedly during dialysis unless the pipette carries nucleotides:
2-5 mM Mg-ATP greatly retarded rundown and a creatine phosphate / creatine phosphokinase
regenerating system stabilised the current enough to record for up to 3 hours (Forscher &
Oxford 1985). Bracket the family with a single sweep at the peak test potential before and
after; interleave drug and control. Series resistance is the second problem: Ca2+ currents
are large and activate steeply, and an uncompensated access resistance can make the I-V
foot look unstable. Third, dihydropyridine potency is state dependent - high affinity for
the inactivated state (Bean 1984) - so block measured at a -40 mV holding does not transfer
to a cell held at -80 mV, and the 10 uM nifedipine figure below is tied to its holding
potential. Finally, subtype mixture is strongly preparation dependent (Lipscombe et al.
2004; Catterall 2011).

**Pharmacology.** Nifedipine 1-10 uM (10 uM gave about 60 percent block of L at a holding
that inactivated half the L channels; Fox et al. 1987), light sensitive. Nimodipine
1-10 uM, same caveats. Bay K 8644 as an L-type agonist to confirm rather than remove L: it
strongly increases L opening probability but not T or N (Nowycky et al. 1985; mode-shifting
action in Hess et al. 1984) - the working concentration is listed as general practice.
Cd2+ 20-50 uM blocks more than 90 percent of N and L while sparing T, and 200 uM blocks all
three (Fox et al. 1987). omega-conotoxin GVIA and omega-agatoxin IVA separate the non-L
high-threshold current (omega-Aga-IVA K_D about 2 nM for P-type with no effect on T, L or
N; Mintz et al. 1992), but a substantial fraction of neuronal high-threshold current
resists both dihydropyridines and omega-conotoxin (Regan et al. 1991), so do not label the
dihydropyridine-resistant current N-type by default. Ba2+ 2-10 mM as charge carrier gives
bigger L and N currents and removes Ca2+-dependent inactivation, but it is not neutral: T
is about equally permeable to Ca2+ and Ba2+ while L and N are much more permeable to Ba2+
(Fox et al. 1987), so Ba2+ changes the apparent T-to-HVA ratio. Internal must be K+-free,
Cs+- and TEA-based, as in Forscher & Oxford 1985.

---

## `ca-t-activation.toml` - T-type / LVA Ca2+ activation I-V

Fifteen sweeps from -85 to -15 mV in **5 mV** steps, 200 ms, from a -100 mV holding. The
increments are small on purpose: the T-type activation range is only about 40 mV wide, and
10 mV steps give too few points to fit. In rat thalamocortical relay neurones the
low-threshold current activated near -65 mV and inactivated completely for steps up to
-35 mV, with activation time constants falling from 8 to 2 ms and inactivation from 50 to
20 ms between -60 and -10 mV at 23 C (Coulter et al. 1989). The holding of -100 mV gives
about 93 percent availability on their steady-state Boltzmann (V_half -83.5 mV, slope
6.3 mV). The family stops at -15 mV because above about -30 mV high-threshold current
appears and T inactivation stops being a single exponential (Coulter et al. 1989).

**Commonly goes wrong.** Temperature: every T-current property has a Q10 above 2.5 (Coulter
et al. 1989), so a tau at 23 C is roughly a factor of two from the same cell at 35 C.
Bandwidth: the peak arrives within 10-20 ms, so sample fast and do not clip it with a
narrow filter. Holding potential: at -80 mV instead of -100 mV roughly half the current is
gone and the whole I-V scales down, so a mismatch between amplifier and `holding_mv` is not
a detail. Space clamp interacts specifically with the T-type window current, where
activation and inactivation overlap: a poorly clamped dendritic compartment sitting in the
window contributes standing current that is not part of the step response (the window
component was demonstrated directly by Dreyfus et al. 2010). Rundown as for HVA.

**Pharmacology, and the one that is most often got wrong.** Ni2+ is **not** a T-type
blocker in general: Cav3.2 (alpha-1H) is half-blocked at 13 uM, but Cav3.3 (alpha-1I)
needs 216 uM and Cav3.1 (alpha-1G) 250 uM, and those higher concentrations also affect
high-voltage-activated Ca2+ current (Lee et al. 1999). Low micromolar Ni2+ is a Cav3.2
test. The often-quoted 100 uM figure comes from chick sensory neurones, where it strongly
reduced T with little effect on N and L (Fox et al. 1987) - true there, not universal.
TTA-P2 is the clean tool: IC50 22 nM in thalamocortical and reticular thalamic neurones,
1 uM blocking 96 percent of T with no action on HVA Ca2+ currents, Na+ currents, action
potentials or glutamatergic and GABAergic synaptic currents (Dreyfus et al. 2010).
Mibefradil is marked **non-selective** throughout the gallery: in the micromolar range it
inhibited L-, N-, P/Q- and R-type channels, with the non-L types *more* sensitive than L,
and block was 30- to 70-fold stronger for the inactivated state and enhanced by
stimulation frequency (Bezprozvanny & Tsien 1995). Cd2+ 20-50 uM is a useful negative
control, since it spares T while removing N and L (Fox et al. 1987).

---

## `ca-t-steady-state-inactivation.toml` - T-type availability

Thirteen sweeps condition for 1 s from -110 to -50 mV in 5 mV steps, then test at a fixed
-40 mV for 200 ms. Normalise the test peak and fit a Boltzmann; the target to recognise is
V_half -83.5 mV with slope factor 6.3 mV in rat thalamocortical relay neurones (Coulter et
al. 1989). The -40 mV test sits near the peak of the T-type I-V while high-threshold
current is still small (Coulter et al. 1989; Fox et al. 1987). 1 s of conditioning is the
conventional compromise between reaching steady state and fitting the sweep inside 3.8 s.

**Commonly goes wrong.** Any state-dependent drug corrupts this curve specifically, because
the conditioning axis is the inactivation axis: mibefradil's 30- to 70-fold preference for
the inactivated state (Bezprozvanny & Tsien 1995) and Ni2+'s voltage-dependent block (Lee
et al. 1999) both make apparent potency vary along the x-axis, shifting the fitted V_half.
Use TTA-P2 if a V_half under drug is needed. 1 s is not infinite: at the foot of the curve
inactivation is still developing, so the hyperpolarised end is slightly overestimated and
V_half comes out marginally positive of truth - a systematic offset, so keep the duration
fixed. Rundown is worse here than in the activation family because each sweep is 1.6 s and
the family runs over a minute. Space clamp flattens the slope factor. Cav3 subtype
composition sets both V_half and kinetics (Perez-Reyes 2003).

---

## `ca-t-recovery.toml` - T-type recovery from inactivation

Sixteen sweeps: 150 ms at -40 mV, a gap at -100 mV growing from 20 ms to 3020 ms in 200 ms
increments, then an identical 150 ms pulse. This family uses almost the whole available
sweep length, which is why the increment is coarse. **Do not expect a single exponential.**
In rat thalamocortical relay neurones recovery was explicitly non-exponential, with a major
component of 70-80 percent of the total that was not very voltage sensitive negative to
-90 mV - 251 ms at -92 mV and 225 ms at -112 mV at 23 C - plus a smaller voltage-sensitive
component (Coulter et al. 1989). Fit two exponentials, and report time-to-half-recovery as
well. 150 ms at -40 mV is five to seven inactivation time constants, which is adequate
(Coulter et al. 1989), but verify that the shortest-gap sweep shows almost no P2 transient.

**Commonly goes wrong.** Linear gap spacing again: with a fast component near 250 ms, only
the first two or three sweeps sample the rise. Run a companion family with a 40 ms
increment covering 20-620 ms and fit both. The recovery time constant belongs to the gap
potential: at -100 mV recovery is near its voltage-insensitive plateau, at -70 or -80 mV it
is far slower. Rundown interacts badly with this protocol in particular, because the gap
grows monotonically across the family, so monotonic rundown of P2 looks exactly like a slow
recovery component - normalising each sweep to its own P1 is what saves it, so use the
ratio, never the amplitude.

---

## `ca-t-deactivation.toml` - T-type deactivation tails

Eight sweeps: 20 ms at -40 mV to open the channels, then a tail step from -120 to -50 mV in
10 mV increments for 100 ms. Fit each decaying tail with a single exponential for the
deactivation time constant at that potential, and plot tau against tail potential. The
extrapolated tail amplitude is also an independent route to an activation curve. The 20 ms
activating step is about five activation time constants at -40 mV while inactivation has
removed only part of the current (activation tau 8 to 2 ms, inactivation 50 to 20 ms over
-60 to -10 mV at 23 C; Coulter et al. 1989).

**This is the family most likely to produce an instrument artefact rather than a
measurement.** T-type deactivation at -120 mV is a few milliseconds or less, so three
things must be right. Sampling and filtering: sample at 50 kHz or faster and keep the
filter at least five times the expected rate. Capacity transient: the tail step is a 20 to
80 mV jump, so the start of every tail is the pipette and cell capacity transient;
compensate carefully, begin the fit after it has settled, and if transient and tail overlap
in time the measurement cannot be made in that cell. Series resistance: the clamp settles
with time constant R_access times C_m, so any tau within a factor of about three of that
product is a lower bound, not a result - report the access resistance and the compensation.
Mibefradil must not be used here at all: it accelerates the decay of Ca2+ channel current
as an open-channel blocker (Bezprozvanny & Tsien 1995) and would produce a fake
deactivation tau. Temperature cuts both ways: at 35 C the tails are at the edge of what the
clamp resolves, at 23 C they are resolvable but not physiological (Q10 above 2.5, Coulter
et al. 1989).

---

## `k-delayed-rectifier.toml` - delayed rectifier K+ with I_A removed

Eleven sweeps: 100 ms at -30 mV to inactivate I_A, then 500 ms test steps from -50 to
+50 mV. Analyse the current at the end of the step against test potential, convert to
conductance and fit a Boltzmann; for comparison, peak activation V_half -9.6 mV with k
13.2 mV for I_K against -18.8 mV and 16.6 mV for I_A in layer 5 nucleated patches (Bekkers
2000). The 500 ms step is long enough both to reach the sustained level and to show the
fast component of slow inactivation (tau about 460 ms, with a second near 4.2 s; Bekkers
2000). Note from the same study that I_K steady-state inactivation has V_half -66.6 mV with
k -9.2 mV, so a -70 mV holding already leaves a substantial fraction inactivated - relevant
before anyone calls the amplitude a density.

**Commonly goes wrong.** "Delayed rectifier" is a wastebasket: what survives the prepulse
is a mixture of Kv2, Kv1 and Kv3 currents plus any Ca2+-activated current the solutions did
not remove, differing between cell types and between soma and dendrite (Coetzee et al.
1999; Storm 1990). The 100 ms prepulse costs about 20 percent of the fast-inactivating
component of I_K (arithmetic from the Bekkers time constant), so amplitudes are
systematically low, and it leaves a standing current, so test current must be measured
above the pre-step baseline. The Kv1-based D-type current sits inside what this family calls
I_K and recovers only over tens of seconds (Storm 1988), so how much of it is present
depends on the interval chosen - a confound that changes if you change `interval_ms`.
Series resistance is at its worst here, since outward K+ currents are the largest a neurone
produces. **Keep TEA out of the background**: it blocks the M-current at 0.7-1.4 mM (Shah
et al. 2002), so low-mM TEA silently removes a different current than the one intended.

---

## `m-current-deactivation.toml` - M-current (Kv7/KCNQ) relaxations

Six sweeps step from a -25 mV holding to between -30 and -80 mV for 1.5 s. This is a
deactivation measurement, not an activation family: from a depolarised holding where
M-channels are open, each step to a more negative potential gives a relaxation as they
close. The relaxation amplitude - instantaneous current after the capacity transient minus
the steady current at the end of the step - is proportional to the M conductance open at
the holding potential; plot against step potential, and fit each relaxation for the
deactivation time constant. M-current has no inactivation, so there is no availability
curve to measure: this family plus a drug subtraction is the whole standard interrogation.
The current is the muscarine-sensitive K+ current of Brown & Adams (1980), carried by
Kv7/KCNQ channels (Wang et al. 1998), with KCNQ2, KCNQ3 and KCNQ5 contributing in cultured
hippocampal pyramidal neurones (Shah et al. 2002).

**Commonly goes wrong.** The holding potential is harsh: at -25 mV the cell sits far
positive of rest for the whole family, with standing Ca2+ entry and a large holding current,
and not every cell tolerates it - if it will not hold, move `holding_mv` to -30 or -35 and
accept a smaller signal rather than forcing it. M-current depends on membrane PIP2 and runs
down in whole-cell recordings, turning rundown into apparent voltage dependence in a
monotonic family; the classical measurements were made in perforated patch (Shah et al.
2002), which remains the better configuration when amplitude matters. Keep GTP in the
pipette or muscarinic suppression washes out. Contamination is the third problem: the
relaxations can contain deactivating delayed rectifier, Kir, and I_h running the other way
and partly cancelling the M relaxation - the -80 mV step is already inside the I_h
activation range. The drug subtraction, not the shape of the relaxation, is what makes it
M-current.

**Pharmacology.** Linopirdine 3-10 uM (IC50 3.6 +/- 1.5 uM in perforated patch from
cultured rat hippocampal pyramidal neurones; Shah et al. 2002). XE991, a more potent
analogue from the same series (EC50 490 nM against 4.2 uM for linopirdine on evoked ACh
release; Zaczek et al. 1998) - working concentration listed as general practice. TEA is
listed as a problem rather than a tool: IC50 0.7 mM in 70 percent of cells and 1.4 mM in
the rest, with the residual abolished by linopirdine (Shah et al. 2002). A muscarinic
agonist identifies the pathway rather than the channel.

---

## `general-iv.toml` - survey I-V

Fifteen sweeps from -110 to +30 mV, 500 ms, from -70 mV. Isolates nothing by design: this
is the first family to run on an unfamiliar cell, before any drug. Take two I-V curves from
the same traces - instantaneous current just after the capacity transient, and steady-state
current at the end of the step - and the difference is the time-dependent, voltage-gated
part. The signatures to look for, and the family to run next: a slow inward relaxation on
hyperpolarising steps (I_h), an inward transient near -40 mV (T-type), a fast outward
transient (I_A), a sustained outward current (delayed rectifier), a slow outward relaxation
on small depolarising steps (M-current).

**Commonly goes wrong.** Escaped action potentials, as a notch or fast blip on the rising
phase of an outward current at the first step positive to about -40 mV; that is a lost axon,
not an interesting conductance, and TTX 0.5-1 uM removes it. Series-resistance error is
worst at the positive end. A growing leak at -110 mV across the family means the seal is
failing and every later sweep is suspect, so re-run the first sweep at the end. Do not fit
biophysical parameters to a somatic survey I-V from a cell with dendrites (Bar-Yehuda &
Korngreen 2008; Williams & Mitchell 2008).

---

## `passive-check.toml` - passive properties

Five sweeps of 2 to 10 mV hyperpolarising steps from -70 mV, 200 ms, three repeats
averaged. Below the activation range of everything in this gallery except a trace of I_h
and the standing Kir conductance. Three numbers: input resistance from the reciprocal slope
of a linear fit of steady-state current against step potential (five small steps rather
than one, so that curvature - meaning something is gating - is visible); capacitance from
the integral of the capacity transient divided by the voltage step, or from the transient's
time constant divided by access resistance; access resistance from the transient peak. Run
it at the start and end of every recording and keep the numbers with the data.

**Commonly goes wrong.** A 2 mV step on a 200 MOhm cell is 10 pA, so the measurement is
noise-limited - hence the repeats and the range of step sizes. The capacitance is not a
clean number in a neurone with dendrites: the charging transient is multi-exponential
because dendrites charge through axial resistance, so a single-exponential fit
underestimates total membrane area and depends on the fitting window. Report how you
measured it, not just a value in pF; the amplifier's own whole-cell compensation reading is
a different estimate and will not agree. Do not compensate capacitance or series resistance
before running this family if you intend to measure them from it. A drifting holding current
between the start and end of a recording is the most sensitive early sign of a failing cell
- more sensitive than input resistance, which rises as a cell seals over and falls as it
leaks.

---

## Values that are general practice, unreferenced

Everything below appears in the templates but is **not** backed by a reference we checked.
It is conventional practice; treat it as a starting point and verify against your own
preparation's literature.

- **All segment potentials, durations, step sizes, sweep counts and intervals.** These are
  design choices made to fit the format's limits and to bracket the published parameters
  cited above. No paper prescribes this exact family. In particular: the -70 mV tail
  potential in `ih-activation`, the -20 mV / 60 ms inactivating prepulse in the I_A pair,
  the -30 mV / 100 ms prepulse in `k-delayed-rectifier`, the +40 mV test in the I_A
  families, and the -40 mV conditioning and test pulses in the T-type two-pulse families.
  Published protocols vary in all of these.
- **Bay K 8644 working concentration (~1 uM).** The selectivity claim - it increases L
  opening probability but not T or N - is from Nowycky et al. 1985; the concentration is
  not. The statement that its enantiomers do not act alike is also unreferenced here.
- **XE991 working concentration (3-10 uM) on M-current.** The compound and its potency
  relative to linopirdine on evoked ACh release are from Zaczek et al. 1998; the M-current
  working concentration is not. Linopirdine's 3-10 uM working range is extrapolated from a
  referenced IC50 of 3.6 uM (Shah et al. 2002).
- **alpha-dendrotoxin concentration ("sub-micromolar").** The Kv1 / D-current selectivity
  is from Metz et al. 2007; the concentration is not.
- **omega-conotoxin GVIA and omega-agatoxin IVA working concentrations.** Deliberately
  omitted. Only omega-Aga-IVA's K_D of about 2 nM for P-type current is referenced (Mintz
  et al. 1992).
- **Nimodipine 1-10 uM.** Only nifedipine at 10 uM is referenced (Fox et al. 1987); the
  nimodipine range is practice, and Lipscombe et al. 2004 is cited for its use in neurones,
  not for a concentration.
- **TTX 0.5-1 uM.** 1 uM is referenced via Dickson et al. 2000; the 0.5 uM lower end is
  practice. Hille 2001 is cited for the mechanism, not the bath concentration.
- **Lower ends of several ranges**: 4-AP 3 mM (5 mM referenced, Bekkers 2000; IC50 about
  1 mM, Jackson & Bean 2007), TEA 10 mM external in Ca2+ recordings (external TEA is
  referenced in Forscher & Oxford 1985 without a concentration), Cd2+ 100 uM (200 uM
  referenced, Fox et al. 1987), Ba2+ 2 mM as charge carrier (3-10 mM referenced, Fox et al.
  1987).
- **Internal and external solution recipes** other than the anti-rundown nucleotides.
  Mg-ATP 2-5 mM and the creatine phosphate / creatine phosphokinase regenerating system are
  referenced (Forscher & Oxford 1985), as is the general strategy of TTX plus internal Cs+
  plus external TEA plus internal EGTA. The specific salt concentrations, HEPES, EGTA,
  GTP and pH values are ordinary practice.
- **The arithmetic estimates of how much I_K the inactivating prepulses cost** (about
  10-15 percent in the I_A pair, about 20 percent in `k-delayed-rectifier`). These are
  computed from Bekkers' (2000) measured inactivation time constants, not measured.
- **Instrumentation advice**: sampling at 50 kHz, filter at five times the expected rate,
  70-80 percent series-resistance compensation, the 10 MOhm / 50 pF worked examples, and
  the "discard if the bracketing sweep has fallen more than about 10 percent" rule of thumb.
- **The liquid-junction-potential magnitude ("of the order of 10 mV")** quoted at the top of
  this file.

## What the format does not express

Things these protocols want that `kind = "segments"` cannot do, or that the templates do
not use yet:

1. **Gaps spaced in equal ratios.** The format has them now: a segment's
   `duration_ms = { log_from = 2, log_to = 1000 }`, or a list of values, one a sweep. The
   two recovery templates are still written with linear gaps, as first drafted; their
   `watch_for` says how to change them.
2. **Steps longer than the stretch.** A true steady-state I_h activation curve needs 5-10 s
   hyperpolarising steps; with `wave_s = 4` a sweep is at most 3850 ms, and the
   `ih-activation` notes say what that costs. A larger `wave_s` makes the stretch longer.
3. **Leak subtraction (P/N).** Every Ca2+ family in this gallery is analysed after leak
   subtraction in practice. dimna does none.
4. **Ramps.** Not in the format. Worth recording that the standard interrogation of
   several currents - the I_h and T-type window currents, and instantaneous I-V relations
   - conventionally uses a slow ramp, and that no template here can replace it.
5. **Shuffled sweep order.** The format has it now: `order = "shuffled"` plays each pass
   through the family in an order of its own (`seed` to fix it), and the recording says
   which sweep of the family each was. No template uses it yet; several families would
   gain from it, because the independent variable advances monotonically while rundown
   advances monotonically too.
6. **A bracketing or reference sweep inside a family.** The fix for rundown in the Ca2+ and
   M-current families is a repeat of one sweep at the start and end, which still means
   running a separate single-sweep protocol by hand (or a list of values that repeats the
   first at the end).
7. **A declared pairing between families.** `ia-activation.toml` and
   `ia-activation-prepulse-inactivated.toml` are only useful together, interleaved, and the
   same is true of every drug-subtraction control. The format has no way to say "these two
   are a pair, alternate them".
8. **Recording temperature and solutions as fields.** Both change the meaning of every
   number in the file, and both still live only in prose inside `[hints]`.

## References

Confirmed against PubMed; each is cited in at least one template.

Some templates also list a topical review in `references` that is not the source of any
number in that file - Hille 2001, Huguenard 1996, Coetzee et al. 1999, Jerng et al. 2004,
Birnbaum et al. 2004, Perez-Reyes 2003, Robinson & Siegelbaum 2003, Kim et al. 2005,
Catterall 2011, Lipscombe et al. 2004. Those are further reading. Every concentration and
every kinetic value quoted in a template is attributed inline to a primary paper, or else
listed above under general practice.

- Bar-Yehuda D, Korngreen A (2008) Space-clamp problems when voltage clamping neurons
  expressing voltage-gated conductances. J Neurophysiol 99:1127-1136.
  DOI 10.1152/jn.01232.2007 (PMID 18184885)
- Bean BP (1984) Nitrendipine block of cardiac calcium channels: high-affinity binding to
  the inactivated state. Proc Natl Acad Sci USA 81:6388-6392. DOI 10.1073/pnas.81.20.6388
  (PMID 6093100)
- Bekkers JM (2000) Properties of voltage-gated potassium currents in nucleated patches
  from large layer 5 cortical pyramidal neurons of the rat. J Physiol 525:593-609.
  DOI 10.1111/j.1469-7793.2000.t01-1-00593.x (PMID 10856115)
- Bezprozvanny I, Tsien RW (1995) Voltage-dependent blockade of diverse types of
  voltage-gated Ca2+ channels expressed in Xenopus oocytes by the Ca2+ channel antagonist
  mibefradil (Ro 40-5967). Mol Pharmacol 48:540-549 (PMID 7565636)
- Biel M, Wahl-Schott C, Michalakis S, Zong X (2009) Hyperpolarization-activated cation
  channels: from genes to function. Physiol Rev 89:847-885.
  DOI 10.1152/physrev.00029.2008 (PMID 19584315)
- Birnbaum SG, Varga AW, Yuan LL, Anderson AE, Sweatt JD, Schrader LA (2004) Structure and
  function of Kv4-family transient potassium channels. Physiol Rev 84:803-833.
  DOI 10.1152/physrev.00039.2003 (PMID 15269337)
- BoSmith RE, Briggs I, Sturgess NC (1993) Inhibitory actions of ZENECA ZD7288 on
  whole-cell hyperpolarization activated inward current (If) in guinea-pig dissociated
  sinoatrial node cells. Br J Pharmacol 110:343-349.
  DOI 10.1111/j.1476-5381.1993.tb13815.x (PMID 7693281)
- Brown DA, Adams PR (1980) Muscarinic suppression of a novel voltage-sensitive K+ current
  in a vertebrate neurone. Nature 283:673-676. DOI 10.1038/283673a0 (PMID 6965523)
- Catterall WA (2011) Voltage-gated calcium channels. Cold Spring Harb Perspect Biol
  3:a003947. DOI 10.1101/cshperspect.a003947 (PMID 21746798)
- Coetzee WA, Amarillo Y, Chiu J, Chow A, Lau D, McCormack T, Moreno H, Nadal MS, Ozaita A,
  Pountney D, Saganich M, Vega-Saenz de Miera E, Rudy B (1999) Molecular diversity of K+
  channels. Ann N Y Acad Sci 868:233-285. DOI 10.1111/j.1749-6632.1999.tb11293.x
  (PMID 10414301)
- Coulter DA, Huguenard JR, Prince DA (1989) Calcium currents in rat thalamocortical relay
  neurones: kinetic properties of the transient, low-threshold current. J Physiol
  414:587-604. DOI 10.1113/jphysiol.1989.sp017705 (PMID 2607443)
- Dickson CT, Magistretti J, Shalinsky MH, Fransen E, Hasselmo ME, Alonso A (2000)
  Properties and role of I_h in the pacing of subthreshold oscillations in entorhinal
  cortex layer II neurons. J Neurophysiol 83:2562-2579. DOI 10.1152/jn.2000.83.5.2562
  (PMID 10805658)
- Dreyfus FM, Tscherter A, Errington AC, Renger JJ, Shin HS, Uebele VN, Crunelli V,
  Lambert RC, Leresche N (2010) Selective T-type calcium channel block in thalamic neurons
  reveals channel redundancy and physiological impact of I_T window. J Neurosci 30:99-109.
  DOI 10.1523/JNEUROSCI.4305-09.2010 (PMID 20053892)
- Forscher P, Oxford GS (1985) Modulation of calcium channels by norepinephrine in
  internally dialyzed avian sensory neurons. J Gen Physiol 85:743-763.
  DOI 10.1085/jgp.85.5.743 (PMID 2582078)
- Fox AP, Nowycky MC, Tsien RW (1987) Kinetic and pharmacological properties distinguishing
  three types of calcium currents in chick sensory neurones. J Physiol 394:149-172.
  DOI 10.1113/jphysiol.1987.sp016864 (PMID 2451016)
- Gasparini S, DiFrancesco D (1997) Action of the hyperpolarization-activated current (Ih)
  blocker ZD 7288 in hippocampal CA1 neurons. Pflugers Arch 435:99-106.
  DOI 10.1007/s004240050488 (PMID 9359908)
- Harris NC, Constanti A (1995) Mechanism of block by ZD 7288 of the
  hyperpolarization-activated inward rectifying current in guinea pig substantia nigra
  neurons in vitro. J Neurophysiol 74:2366-2378. DOI 10.1152/jn.1995.74.6.2366
  (PMID 8747199)
- Hess P, Lansman JB, Tsien RW (1984) Different modes of Ca channel gating behaviour
  favoured by dihydropyridine Ca agonists and antagonists. Nature 311:538-544.
  DOI 10.1038/311538a0 (PMID 6207437)
- Hille B (2001) Ion Channels of Excitable Membranes, 3rd ed. Sinauer Associates,
  Sunderland MA
- Hoffman DA, Magee JC, Colbert CM, Johnston D (1997) K+ channel regulation of signal
  propagation in dendrites of hippocampal pyramidal neurons. Nature 387:869-875.
  DOI 10.1038/43119 (PMID 9202119)
- Huguenard JR (1996) Low-threshold calcium currents in central nervous system neurons.
  Annu Rev Physiol 58:329-348. DOI 10.1146/annurev.ph.58.030196.001553 (PMID 8815798)
- Huguenard JR, Prince DA (1992) A novel T-type current underlies prolonged
  Ca2+-dependent burst firing in GABAergic neurons of rat thalamic reticular nucleus.
  J Neurosci 12:3804-3817. DOI 10.1523/JNEUROSCI.12-10-03804.1992 (PMID 1403085)
- Jackson AC, Bean BP (2007) State-dependent enhancement of subthreshold A-type potassium
  current by 4-aminopyridine in tuberomammillary nucleus neurons. J Neurosci
  27:10785-10796. DOI 10.1523/JNEUROSCI.0935-07.2007 (PMID 17913912)
- Jerng HH, Pfaffinger PJ, Covarrubias M (2004) Molecular physiology and modulation of
  somatodendritic A-type potassium channels. Mol Cell Neurosci 27:343-369.
  DOI 10.1016/j.mcn.2004.06.011 (PMID 15555915)
- Kim J, Wei DS, Hoffman DA (2005) Kv4 potassium channel subunits control action
  potential repolarization and frequency-dependent broadening in rat hippocampal CA1
  pyramidal neurones. J Physiol 569:41-57. DOI 10.1113/jphysiol.2005.095042
  (PMID 16141270)
- Lee JH, Gomora JC, Cribbs LL, Perez-Reyes E (1999) Nickel block of three cloned T-type
  calcium channels: low concentrations selectively block alpha1H. Biophys J 77:3034-3042.
  DOI 10.1016/S0006-3495(99)77134-1 (PMID 10585925)
- Lipscombe D, Helton TD, Xu W (2004) L-type calcium channels: the low down.
  J Neurophysiol 92:2633-2641. DOI 10.1152/jn.00486.2004 (PMID 15486420)
- McCormick DA, Pape HC (1990) Properties of a hyperpolarization-activated cation current
  and its role in rhythmic oscillation in thalamic relay neurones. J Physiol 431:291-318.
  DOI 10.1113/jphysiol.1990.sp018331 (PMID 1712843)
- Metz AE, Spruston N, Martina M (2007) Dendritic D-type potassium currents inhibit the
  spike afterdepolarization in rat hippocampal CA1 pyramidal neurons. J Physiol
  581:175-187. DOI 10.1113/jphysiol.2006.127068 (PMID 17317746)
- Mintz IM, Adams ME, Bean BP (1992) P-type calcium channels in rat central and peripheral
  neurons. Neuron 9:85-95. DOI 10.1016/0896-6273(92)90223-z (PMID 1321648)
- Nowycky MC, Fox AP, Tsien RW (1985) Three types of neuronal calcium channel with
  different calcium agonist sensitivity. Nature 316:440-443. DOI 10.1038/316440a0
  (PMID 2410796)
- Perez-Reyes E (2003) Molecular physiology of low-voltage-activated T-type calcium
  channels. Physiol Rev 83:117-161. DOI 10.1152/physrev.00018.2002 (PMID 12506128)
- Regan LJ, Sah DW, Bean BP (1991) Ca2+ channels in rat central and peripheral neurons:
  high-threshold current resistant to dihydropyridine blockers and omega-conotoxin. Neuron
  6:269-280. DOI 10.1016/0896-6273(91)90362-4 (PMID 1847065)
- Robinson RB, Siegelbaum SA (2003) Hyperpolarization-activated cation currents: from
  molecules to physiological function. Annu Rev Physiol 65:453-480.
  DOI 10.1146/annurev.physiol.65.092101.142734 (PMID 12471170)
- Shah M, Mistry M, Marsh SJ, Brown DA, Delmas P (2002) Molecular correlates of the
  M-current in cultured rat hippocampal neurons. J Physiol 544:29-37.
  DOI 10.1113/jphysiol.2002.028571 (PMID 12356878)
- Storm JF (1988) Temporal integration by a slowly inactivating K+ current in hippocampal
  neurons. Nature 336:379-381. DOI 10.1038/336379a0 (PMID 3194020)
- Storm JF (1990) Potassium currents in hippocampal pyramidal cells. Prog Brain Res
  83:161-187. DOI 10.1016/s0079-6123(08)61248-0 (PMID 2203097)
- Wang HS, Pan Z, Shi W, Brown BS, Wymore RS, Cohen IS, Dixon JE, McKinnon D (1998) KCNQ2
  and KCNQ3 potassium channel subunits: molecular correlates of the M-channel. Science
  282:1890-1893. DOI 10.1126/science.282.5395.1890 (PMID 9836639)
- Williams SR, Mitchell SJ (2008) Direct measurement of somatic voltage clamp errors in
  central neurons. Nat Neurosci 11:790-798. DOI 10.1038/nn.2137 (PMID 18552844)
- Zaczek R, Chorvat RJ, Saye JA, Pierdomenico ME, Maciag CM, Logue AR, Fisher BN,
  Rominger DH, Earl RA (1998) Two new potent neurotransmitter release enhancers,
  10,10-bis(4-pyridinylmethyl)-9(10H)-anthracenone and
  10,10-bis(2-fluoro-4-pyridinylmethyl)-9(10H)-anthracenone: comparison to linopirdine.
  J Pharmacol Exp Ther 285:724-730 (PMID 9580619)

