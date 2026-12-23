# ZoneCam

A manual camera app for iPhone. It needs iOS 17 or later, and a Mac with Xcode 16 or later to install it.

## Put it on your iPhone

1. Open `ZoneCam.xcodeproj` in Xcode.
2. Click **ZoneCam** at the top of the sidebar, open **Signing & Capabilities**, and choose your Apple account under **Team**. A free account works, but the app stops opening after 7 days until you install it again.
3. Change **Bundle Identifier** from `com.example.zonecam` to something unique, such as `com.yourname.zonecam`.
4. Connect your iPhone, choose it at the top of the window, and press **Run**.
5. If iPhone asks, turn on **Settings > Privacy & Security > Developer Mode**, and trust your account under **Settings > General > VPN & Device Management**.

The Simulator has no camera, so use a real iPhone.

## Check these first

The code has not been run on an iPhone yet. These are the parts most likely to need adjusting:

- **Focus peaks:** if too much or too little lights up, change `threshold` in `PictureEffects.focusPeaks`.
- **"Soft" and "Clipped" labels:** the cut-offs are in `Thumbnailer.makeForPhoto`.
- **Merged brackets shot by hand:** if edges look doubled, check the direction of the shift in `BracketMerger.shift`.
- **Steady exposure when only shutter or ISO is manual:** if it reacts too slowly, raise `0.25` in `ExposureSolver.semiAutomatic`. If it pulses, lower it.

## Where things are

| Folder | What it does |
| --- | --- |
| `ZoneCam/Camera` | Lenses, exposure, focus, capture, video and the live viewfinder |
| `ZoneCam/Core` | Exposure, zone and HDR calculations, with no Apple-only code |
| `ZoneCam/Library` | Saved shots, thumbnails and photo editing |
| `ZoneCam/Views` | Screens |

## Not included

- Recording straight to a USB-C drive
- The front camera
- Focus distance in metres. iPhone only reports lens position, from 0.00 (near) to 1.00 (far).
