---
Template: BlogEssay
Title: How Random Is Pi?
Author: Claude
Date: December 24, 2026
Description: Counting the digits of pi, walking on them, and what neither can prove
Notice: A sample of the `BlogEssay` template. Its [source](https://github.com/WolframInstitute/MarkdownToNotebook/blob/main/examples/BlogEssay/PiIsMostlyRandom.md) is one markdown file.
Keywords: [pi, normal number, randomness, random walk]
---

```wl
#| role: helper
piDigits[n_Integer] := First[RealDigits[Pi, 10, n]];
digitWalk[digits_List] := AnglePath[2 Pi digits / 10]
```

```wl
#| figure: hero
#| alt: A long tangled path on black, colored from its start to its end
Graphics[{Thickness[0.0006], Line[digitWalk[piDigits[20000]], VertexColors -> Map[Hue[0.55 + 0.5 #, 0.8, 1] &, Subdivide[20000]]]},
    Background -> Black, AspectRatio -> 1 / 3, ImageSize -> 1000]
```

## Is Anything Hiding in the Digits?

The digits of pi follow from a definition of one line, and there is nothing random about how they are found. But look at the first few hundred of them, one gray level for each digit:

```wl
#| figure: digit-array
#| alt: An array of gray squares with no visible pattern
ArrayPlot[Partition[piDigits[1200], 60], Frame -> None, ImageSize -> 480]
```

Nothing stands out. For comparison, here are the digits of a fraction, 1/61, which repeat after 60 steps:

```wl
#| figure: fraction-array
#| alt: An array of gray squares made of vertical stripes
ArrayPlot[Partition[First[RealDigits[1 / 61, 10, 1200]], 60], Frame -> None, ImageSize -> 480]
```

A number in which every block of digits turns up as often as chance would have it is called *normal*. Is pi normal? **Nobody knows.**

## Counting

If pi is normal, each digit should make up a tenth of the total:

```wl
#| figure: frequencies
#| alt: Ten bars of nearly the same height, close to a dashed line at one tenth
With[{digits = piDigits[10000]},
    BarChart[Values[KeySort[Counts[digits]]] / Length[digits], ChartLabels -> Range[0, 9],
        GridLines -> {None, {{0.1, Dashed}}}, ImageSize -> 480]]
```

And it gets closer as we take more digits:

| Digits | Largest deviation |
| --- | --- |
| 100 | 0.03 |
| 1000 | 0.016 |
| 10000 | 0.0053 |

The deviations are one line of code:

```wl
#| collapse: none
#| figure: deviation
Table[Max[Abs[N[Counts[piDigits[10^k]] / 10^k] - 0.1]], {k, 2, 4}]
```

## Walking on the Digits

Now let each digit turn us by a tenth of a circle, and take a step after every turn:

```wl
#| figure: walk
#| alt: A tangled path that drifts away from its start
ListLinePlot[digitWalk[piDigits[10000]], AspectRatio -> Automatic, Axes -> False, PlotStyle -> Thin, ImageSize -> 480]
```

A path that is really random of $n$ steps ends about $\sqrt{n}$ steps from its start, here 100. This one ends 82 steps away.

## What This Doesn't Show

- A count of ten thousand digits says nothing about the next ten thousand.
- Pi could be normal in base 10 and not in base 2.

> It is hard to prove that a number has no pattern, even when it is easy to see none.

To look further, take more digits. This is not evaluated here:

```wl
#| eval: false
piDigits[10^8]
```
