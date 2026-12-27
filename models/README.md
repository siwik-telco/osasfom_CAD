# Demo models

Four ready-to-run projects. Open one with **File ▸ Open…**, then Run tab ▸ Run.
Each is fully parametric: change a variable and the antenna re-dimensions
itself. All of them radiate along **+Z**, with the E-plane at φ = 90°.

| File | Antenna | Feed | Cells |
|---|---|---|---|
| `patch-rt5880-7.5GHz.osasfomcad` | Microstrip patch, 0.787 mm RT/duroid 5880 | 50 Ω inset microstrip line | 184 k |
| `patch-fr4-2.45GHz.osasfomcad` | Microstrip patch, 1.6 mm FR-4 | Probe through the substrate | 247 k |
| `lpda-lte-700-2700MHz.osasfomcad` | Log-periodic array, 16 dipoles of Ø6 mm tube | 50 Ω at the front of the booms | 566 k |
| `horn-2-4GHz.osasfomcad` | Pyramidal horn on WR-340 | TE₁₀ waveguide port | 1.2 M |

## Results

From this repository's solver, with the settings saved in the files.

| Model | S11 | Directivity |
|---|---|---|
| Patch, RT5880 | −22 dB at 7.50 GHz; below −10 dB over 7.44–7.58 GHz | 7.9 dBi (gain 7.8 dBi) |
| Patch, FR-4 | −33 dB at 2.45 GHz; below −10 dB over 2.42–2.48 GHz | 7.1 dBi (gain 4.0 dBi) |
| LPDA | below −10 dB over 0.67–0.95, 1.00–1.26 and 1.30–2.80 GHz | 9.1 / 9.5 / 9.8 dBi at 0.8 / 2.05 / 2.6 GHz |
| Horn | below −17 dB over 2–4 GHz | 13.3 / 16.0 / 17.9 dBi at 2 / 3 / 4 GHz |

On a mesh of 30 cells per wavelength instead of 20, both patch resonances move
by about 0.5 % or less.

## Notes

**Patches.** Dimensions follow Balanis, chapter 14, cited by equation number in
the variable comments. `k_l` trims the closed-form length to the simulated
resonance: 1.01 on RT5880, 0.9755 on FR-4. After changing `f0_GHz`, `h` or
`eps_r`, set it back to 1 and trim again. `inset_d` and `probe_y` set the match.
A material's εr is a number, not an expression, so change it together with
`eps_r`. Loss is stored as a conductivity, correct at the design frequency.

**LPDA.** Designed for the LTE bands at 700–900, 1700–2400 and 2500–2700 MHz.
Two narrow mismatches, near 0.97 and 1.28 GHz, are where the wave left over
behind the active region returns from the end of the booms. `stub` moves them,
and here it keeps them out of those bands. Below about 670 MHz the antenna is no
longer matched. The tubes are modelled solid: the current flows on the outside,
so the inside makes no difference. The scale factor is called `tau_d` because
`tau` is a built-in constant (2π).

The dipole count does not follow the variables. `n_required` shows how many the
band needs; add or remove dipoles if it moves far from 16.

Expect a run of several minutes. The solver first spends about a minute building
the grid, and the window does not respond until that is done.

**Horn.** The usual range of WR-340 is 2.2–3.3 GHz. It covers 2–4 GHz here
because the port drives a pure TE₁₀ mode into a symmetric horn, which does not
excite the next modes. A coaxial probe would.

Read **directivity**, not gain, for this model. The reported gain and efficiency
come out about 27 dB too low, because the power of a waveguide port is not yet
multiplied by the guide's cross-section. S11 and the pattern shape are not
affected.

The flare walls are slanted, so they are built on the grid as steps. Keep `wall`
above about 1.3 cells, or refine the mesh when making it thinner.
