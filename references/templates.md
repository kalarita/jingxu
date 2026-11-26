# 自适应模板

A template applies tone intent to each image. The engine estimates scene and lighting, then calculates exposure, shadow lift, highlight reduction and vibrance from each image's metrics. It reduces the strength when the candidate creates too many near-white or near-black pixels. The observations use a reduced sRGB image and are useful for comparisons, alongside human review.

## Generate a template

1. Read the job report (the `report` path returned by `plan`). Group the user's selected images by terrain and light; compare the median, upper brightness percentiles and dark pixel fraction. Keep a typical, a darker, and a highlight-limited example where available.
2. Translate the user's visual preference into a median target and upper bounds. For dusk or backlight, preserve the existing contrast and suggest a smaller exposure/shadow allowance. Use an explicit terrain/light selector for the conditions you tested.
3. Write a JSON object with exactly these fields and use `scripts/photo template check PATH`.

```json
{
  "id": "mountain-overcast-natural-v1",
  "terrain": ["mountain"],
  "light": ["dim"],
  "targetMedian": 0.44,
  "maxExposureEV": 0.26,
  "maxShadowLift": 0.13,
  "maxHighlightReduction": 0.13,
  "vibrance": 0.02,
  "maxAddedHighlightClipping": 0.002
}
```

Valid terrain values are `mountain`, `forest`, `water`, `coast`, and `landscape`. Valid light values are `dim`, `daylight`, `backlit`, and `sunset`. An empty list is a wildcard. Numeric ranges are target median 0.25–0.65 in sRGB, max exposure 0–0.5 EV, max shadow lift 0–0.25, max highlight reduction 0–0.35, vibrance −0.12–0.12, and added near-white pixel fraction 0–0.006. ID length is 1–64 lowercase ASCII letters, digits, or hyphens.

For a trial, pass the JSON to `replan JOB --item N --template-file PATH` (repeat `--item N` for multiple representative photos). Compare the rendered previews and the before/after metrics. Only use `template add PATH` once the user wants to reuse it. Repeated IDs require a new versioned ID. A saved terrain-specific recipe has priority over broad defaults for the matching lighting, and can be selected explicitly with `--template ID`.

## Direct iPhone-style parameters & saved LLM recipes (`recipes.json`)

When the user adds adjustment keywords (without the `jx:` prefix) or caption notes (without `[景序]`) to a preview in **修图 · 重修**, `photo review JOB` sets `needsLLM: true` and returns `userKeywords`, `userNote`, `currentParameters`, and metrics. The LLM outputs a JSON object using Apple Photos / iPhone `-100..100` sliders (`sharpness` `0..100`) and passes it to `replan JOB --item N --params-file PATH --save-recipe ID --recipe-title "..." --recipe-prompt "..."`:

```json
{
  "exposure": 12,
  "brilliance": 18,
  "highlights": -25,
  "shadows": 20,
  "contrast": 8,
  "brightness": 0,
  "blackPoint": 6,
  "saturation": 5,
  "vibrance": 14,
  "warmth": 10,
  "tint": 0,
  "definition": 12,
  "sharpness": 10
}
```

Any omitted field defaults to `0`. Saved recipes live in `~/Library/Application Support/Jingxu Photos/recipes.json` and can be listed with `photo recipe list`, inspected with `photo recipe show ID`, saved with `photo recipe save PATH --id ID`, removed with `photo recipe remove ID`, and applied directly with `--recipe ID` in `plan` or `replan`.
