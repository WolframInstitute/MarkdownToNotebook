---
Template: Presentation
Name: Waves on a String
Subtitle: From one pulse to standing waves
Author: A. N. Author
Date: December 26, 2026
Description: A short talk in which every picture is made by the code on its slide
---

# Waves on a String

```wl
#| role: setup
(* a pulse that moves right and one that moves left *)
pulse[x_] := Exp[-x^2]
string[x_, t_] := pulse[x + 4 - t] + pulse[x - 4 + t]
```

> [!NOTE]
> Welcome everyone, and say that the code of every figure is in the notebook.

# Two pulses pass through each other

The height of the string is the sum of the two pulses.

```wl
#| collapse: input
Plot[Evaluate[Table[string[x, t] + 2 (4 - t), {t, 0, 4}]], {x, -6, 6},
    Axes -> False, PlotRange -> All, ImageSize -> 520, AspectRatio -> 0.45]
```

> [!NOTE]
> Time runs downwards.
>
> - Point at the lowest curve, where the pulses meet.
> - Ask what happens next.

# The wave equation

A wave of speed $c$ satisfies

$$\frac{\partial^2 u}{\partial t^2} = c^2 \frac{\partial^2 u}{\partial x^2}$$

- any shape $f(x - c t)$ solves it
- so does a sum of solutions
  - which is why the pulses pass through each other

```wl
D[f[x - c t], {t, 2}] == c^2 D[f[x - c t], {x, 2}]
```

# Harmonics of a string of length 1

| mode | wavelength | frequency |
|------|------------|-----------|
| 1    | 2          | $c/2$     |
| 2    | 1          | $c$       |
| 3    | 2/3        | $3c/2$    |

## Try it

```wl
#| eval: false
Table[Plot[Sin[n Pi x], {x, 0, 1}], {n, 3}]
```

---

```wl
#| collapse: input
Plot3D[Sin[3 Pi x] Cos[3 Pi t], {x, 0, 1}, {t, 0, 2}, ImageSize -> 380, PlotPoints -> 40]
```

> [!NOTE]
> The third mode in space and time. Leave it on the screen for a moment.

# Play with the pulses

```wl
#| collapse: input
Manipulate[
    Plot[string[x, t], {x, -6, 6}, PlotRange -> {0, 2.2}, ImageSize -> 440, AspectRatio -> 0.4],
    {{t, 1, "time"}, 0, 8}, SaveDefinitions -> True]
```
