# 3D Quick Look preview for 3MF — design (short)

Local fork of graelo/SlicerCompanion. Stays local; pushed to the owner's Gitea for review, no upstream PR unless the owner says.

## Intent
Pressing Space on a `.3mf` in Finder should show the model in 3D that you can spin, zoom and pan, the way macOS
previews STL files. It matters most for the 3MFs Claude produces: Bambu Studio project files (mesh in
`3D/Objects/object_N.model`, pulled in by `p:path` components) and unsliced model 3MFs, many with no embedded
thumbnail at all.

## Goals
- Interactive 3D preview for every 3MF (Bambu/Orca projects, plain core-spec 3MFs).
- Colours: core `basematerials` / `colorgroup`, and the Bambu per-object filament colour.
- Finder thumbnails for 3MFs with **no** embedded image: render the mesh instead of a generic icon.
- G-code / BGCode keep working exactly as now (embedded thumbnail, shown as an image).

## Non-goals
- G-code / BGCode 3D toolpath preview (the owner chose 3MF only).
- Editing, slicing, measuring, plate/bed display.

## Anti-goals (failure even if it "works")
- A preview that hangs or takes seconds on a big mesh (a 2 MB unsliced model, large detailed models).
- Breaking the existing embedded-thumbnail path for any format.
- Changing upstream's thumbnail priority: an embedded 3MF thumbnail still wins in Finder.

## Approaches (the owner picked A)
- **A. Own SceneKit view (picked).** Parse the 3MF mesh ourselves, show it in an `SCNView` with camera control.
  Full control over colours and framing, gives the thumbnail fallback for free, no dependencies.
- B. Convert to a temp STL/USDZ and hand it to Apple's built-in 3D preview. Least code, but untested whether an
  extension may return a 3D file reply, it loses colours, and it writes a temp file per preview.

## How (decided)
- **Preview extension becomes view-based**: `QLIsDataBasedPreview` → false, `PreviewViewController` hosts the view.
  One extension can't be both, so the controller handles all types: 3MF → `SCNView`; G-code/BGCode → `NSImageView`
  with the embedded thumbnail (same `ThumbnailExtractor` call as today). If 3MF mesh parsing fails, fall back to the
  embedded thumbnail image.
- **New `Shared/ThreeMFMesh.swift`**: reuses the existing ZIP reader (made internal, not duplicated). Parses
  `3D/3dmodel.model` with `XMLParser`; follows `<component p:path=… objectid=… transform=…>` into other model parts;
  applies component and `<build><item>` transforms (3MF 3×4 row-major); honours `unit` (scale to mm).
  Output: flat vertex/index buffers grouped by colour.
- **Colour sources, in order**: triangle `pid/p1` → `basematerials` `displaycolor` or `colorgroup` colour; object
  `pid/pindex`; Bambu per-object extruder (`Metadata/model_settings.config`) → `filament_colour` in
  `Metadata/project_settings.config`; else a neutral grey.
- **View**: 3MF Z-up → SceneKit Y-up; camera frames the bounding box from a 3/4 view; `allowsCameraControl`;
  key + fill lights; flat (per-face) normals so printed edges read crisply; background follows light/dark mode.
- **Thumbnail fallback**: thumbnail extension tries the embedded image first (unchanged); if there is none and the
  file is 3MF, render the mesh offscreen with `SCNRenderer.snapshot` at the requested size.
- **Show the look first**: before wiring the extension, a small dev harness renders PNGs of the owner's real 3MFs with the
  same scene code; the owner judges the look (lighting, colour, framing) from those, then it goes into Quick Look.
- **Tests**: parser unit tests (`swift test`) on the repo's sample 3MFs plus small hand-made fixtures (component
  `p:path`, transforms, basematerials, unit scaling).

## Left to the builder
- Performance tactics for big meshes (e.g. parse straight into buffers, cap or decimate above N triangles) as long
  as the anti-goal holds.
- Exact lighting values, within what the owner approves from the harness renders.

## Builder's calls (Claude's, not the owner's — check these)
- Bambu `paint_color` (per-triangle multi-colour painting, e.g. painted 4-colour 3MFs) is **out of v1**: it
  is a subdivision bitstream; v1 shows the object's filament colour. Follow-up if the owner wants it.
- No build-plate grid in v1.
