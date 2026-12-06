# ProScan – LiDAR 3D scanner for iPhone

Native SwiftUI app built on Apple's **Object Capture**: the same engine behind pro scanning apps. You walk around an object, the iPhone Pro's LiDAR and camera grab depth-tagged photos automatically, and the phone builds a real-scale, textured 3D model. Export it as **STL** for printing, **OBJ** for CAD or Blender, or **USDZ** as a full-colour model.

**Needs:** an iPhone 12 Pro or newer Pro model (LiDAR) on iOS 17+. To build it you need a Mac with Xcode 15+, **or** a Windows PC and the included GitHub Actions build (see below).

## Install on your phone

```sh
cd ProScan
./setup.sh          # installs XcodeGen if needed, generates and opens ProScan.xcodeproj
```

In Xcode:

1. Select the **ProScan** target, then **Signing & Capabilities**, and pick your Team. A free Apple ID works.
2. Plug in your iPhone, pick it as the run destination, and press **⌘R**.
3. First time only: on the phone, go to **Settings → General → VPN & Device Management** and trust your developer certificate.

### No Mac? Build on GitHub, install from Windows

1. Push this folder to a GitHub repo. A private repo works.
2. Go to **Actions → Build ProScan IPA → Run workflow**. GitHub compiles the app on its Macs in about 5 minutes. Download **ProScan-ipa** from the run.
3. On Windows, install [Sideloadly](https://sideloadly.io) and iTunes (needed for its USB drivers). Plug in the iPhone, drag in `ProScan.ipa`, sign in with your Apple ID, and press Start.
4. On the phone, go to **Settings → General → VPN & Device Management** and trust the app. Also turn on **Settings → Privacy & Security → Developer Mode**.

With a free Apple ID, the app has to be re-signed every 7 days in Sideloadly (one click). A paid developer account ($149 AUD/yr) extends that to 1 year.

## Scanning like a pro

| Step | What to do |
|---|---|
| **Set up** | Soft, even light. Put the object on a plain, contrasting surface with room to walk all the way around. |
| **Box it** | Tap **Continue**, then drag the box edges until they hug the object. Tap **Start capture**. |
| **Pass 1** | Walk slowly in a full circle at about 30–60 cm. Photos fire automatically; the ring fills as you go. |
| **Pass 2** | **New height**: go round again from higher up, looking down. |
| **Pass 3** | **Flip object**: lay it on its side and scan again to capture the underside. Skip this for soft or symmetric objects. |
| **Build** | Tap **Finish & save**, then **Build 3D model now**. This takes about 2–5 min on the phone. |

Avoid shiny, mirrored or see-through surfaces. A light coat of matte scanning spray (or dry shampoo) makes them scannable.

## Exports

- **STL**: binary, **millimetres, Z-up, centred and sitting on the bed**. It goes straight into Bambu Studio, PrusaSlicer, Cura and other slicers. Choose **Real size** (true-to-life scale from LiDAR) or **Fit height** to scale to any print height.
- **OBJ**: the same print-space geometry, with welded vertices, for CAD or Blender.
- **USDZ**: the original textured model. Tap **View in 3D & AR** to spin it or place it in your room.

Scans are kept in **Files → On My iPhone → ProScan → Scans**.

## Printing on a Bambu Lab printer

Open a scan and tap **Send to Bambu printer**. ProScan exports a print-ready STL at the size you picked and opens the share sheet. Send it to your PC (OneDrive, Google Drive or Mail), drag it into **Bambu Studio**, then tap **Slice plate** and **Print**. ProScan also warns you if the model won't fit a Bambu plate (256 mm, or 180 mm on the A1 mini).

Bambu printers only print files that have been sliced in Bambu Studio on a computer. Bambu Handy can't open an STL, so a phone can't send a scan straight to the printer.

## Pro mode: full detail on a Mac

The phone builds at "reduced" detail. For finer geometry, tap **Send photos to Mac**, AirDrop the zip, unzip it, then run:

```sh
swift mac/reconstruct.swift ~/Downloads/"Scan 1 photos" ~/Desktop/scan1.usdz full --stl
```

Detail levels are `preview`, `reduced`, `medium`, `full` and `raw` (`raw` needs an output folder instead of a `.usdz` file). With `--stl`, the script also writes a print-ready STL next to the model. This needs an Apple-silicon Mac on macOS 12 or later.

## Project layout

```
ProScan/
  ProScanApp.swift                 App entry
  Models/ScanStore.swift           Scan folders + metadata (Documents/Scans/<id>)
  Capture/CaptureModel.swift       ObjectCaptureSession driver (states, feedback, passes)
  Capture/CaptureView.swift        Guided capture UI, tips, pass review (point cloud)
  Reconstruction/Reconstructor.swift   On-device PhotogrammetrySession → model.usdz
  Reconstruction/ReconstructionView.swift  Progress ring, stage, ETA
  Library/LibraryView.swift        Scan list
  Library/ScanDetailView.swift     AR preview, size, STL/OBJ/USDZ export, photo zip
  Export/MeshExporter.swift        USDZ → mm/Z-up triangles, binary STL + OBJ writers
mac/reconstruct.swift              Full-detail Mac reconstruction + STL
project.yml                        XcodeGen spec
```

## Troubleshooting

- **"Object Capture needs… LiDAR"**: the phone has no LiDAR sensor. The app is only for Pro models.
- **The app quits while building a large scan**: add the **Increased Memory Limit** capability in Signing & Capabilities. Or capture fewer photos (about 80–150 is plenty), or use the Mac pipeline.
- **Holes in the model**: do the third (flipped) pass, add light, and move more slowly around tricky areas. You can also tap the shutter button to take extra photos of those areas.
