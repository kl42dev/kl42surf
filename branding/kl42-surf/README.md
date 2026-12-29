# kl42 Surf

Use **kl42 Surf** as live text, with lowercase kl and a space before Surf. Use **by Noscode** as a smaller credit and **Published by Nosco d.o.o.** as the publisher line. Retain the native macOS interface typography, controls, user-selected themes and accessibility settings.

## Solar Exchange

The app uses the original B1 Solar Exchange macOS renditions supplied in the Nosco brand book. Do not redraw, tint, crop, mask, add a wordmark to, or redistribute the full source kit with these files.

| Default · Light | Dark | Colour | Stack |
| --- | --- | --- | --- |
| ![Default](../../WSurf/Assets.xcassets/AppIcon.appiconset/icon_128x128.png) | <img src="../../WSurf/Assets.xcassets/AlternateIcons/AlternateIconDark.imageset/AlternateIconDark.png" width="128" alt="Dark"> | <img src="../../WSurf/Assets.xcassets/AlternateIcons/AlternateIconColour.imageset/AlternateIconColour.png" width="128" alt="Colour"> | <img src="../../WSurf/Assets.xcassets/AlternateIcons/AlternateIconStack.imageset/AlternateIconStack.png" width="128" alt="Stack"> |

The Light artwork is used for Finder, onboarding, About and the default Dock tile. The other three choices affect the running Dock tile only. Each is supplied at 512 and 1024 pixels.

## Maintenance

Source artwork lives in the app catalog. The [checksums](icons.json) pin the approved app exports and the separately archived WSurf website Dock files. Verify a replacement against the approved brand export before updating its checksums. Run `python3 Tools/update-design-system.py --check` and `DockIconTests` after changes.

The [product page](https://kl42.dev/product/kl42surf/) lives in a separate repository. Do not publish the archived WSurf kit to kl42.dev. See [artwork terms](NOTICE).
