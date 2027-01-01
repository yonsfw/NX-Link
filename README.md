# NX Link for iPhone

NX Link connects your iPhone to a Samsung NX Mini camera over Wi-Fi, shows the photos and videos on the camera, and saves the ones you pick to your Photos library.

## What you need

- An iPhone running a recent iOS version, with NX Link installed from Xcode
- A Samsung NX Mini with a working Wi-Fi connection
- The camera and iPhone close to each other

NX Link works in English only. It copies JPEG photos and videos. It does not copy RAW (.SRW) files, and it does not read SD cards directly.

## Set up the camera

1. On the camera, turn on Wi-Fi. Menu names vary, so check the camera manual if you can't find it.
2. Set the Wi-Fi option to **Select files from smartphone**. This is the correct mode for NX Link. **Select files on the camera** will not work.
3. On the iPhone, open **Settings → Wi-Fi** and join the camera's network.

## Copy photos and videos

1. Open NX Link.
2. Tap **Connect** in the top toolbar. The app connects to the camera and loads its gallery.
3. Tap a photo or video to select it. A blue circle and border show it is selected. Tap again to deselect.
4. To select everything that hasn't been saved yet, tap **Select All** at the bottom. Tap **Clear** to deselect all.
5. Tap **Save N** in the top toolbar, where N is the number you've selected.
6. Each photo shows a progress bar while it downloads. When it's saved, it shows a green check. Saved items can't be selected again.
7. Keep NX Link open until all the downloads finish. Closing the app or locking the phone can stop a download.

When NX Link asks for permission to add photos and videos, allow it. The files go to your Photos library.

### How the thumbnails look

- Photos are turned upright in the grid, so they look right.
- Videos show a small video icon in the top-left corner. Their thumbnails are left as the camera recorded them.
- The selection circle is in the top-right corner.

## If something goes wrong

- **Stuck on "Connecting":** check that the camera is in **Select files from smartphone** mode and that the iPhone is on the camera's Wi-Fi. Then force-quit NX Link, turn the camera off and on, and tap **Connect** again.
- **"Camera didn't offer a photo list":** the camera's session may be stale. Turn the camera off and on, then tap **Connect** again.
- **"Device disconnected":** the camera dropped its Wi-Fi connection. Rejoin the camera's network and connect again.

## Keeping the app working

This copy of NX Link is signed with a free Apple ID, which makes it expire after seven days. When it stops opening:

1. Connect the iPhone to the Mac with a cable.
2. Open the project in Xcode.
3. Press **Command R** to reinstall it.

Your saved photos and videos stay in Photos when you reinstall.

## Project notes

- `CameraClient.swift` handles the camera connection, the gallery listing, and downloads.
- `ContentView.swift` holds the screen layout: the grid, selection, progress bars, and toolbar buttons.
- `NXLinkApp.swift` starts the app.
- The app's icon is in the Assets catalog under AppIcon.
