# H59 Health

There's a reasonably-priced screenless 'fitness tracker' band which seems to be known as an 'H59'.

If you're keen to be sure that any data you collect with such a device doesn't get shared anywhere other than where you want it to, you're in luck, because it doesn't seem to require any proprietary software to pull data from it.

This project is just a very simple app for iPhone, with small enough source that you can audit it yourself.

It:
* Connects to the device over Bluetooth
* Pulls data from it
* Writes it directly to Apple Health

The app uses a write-only HealthKit permission request, so it can't even read data back later.

To be more sure that this happens at least once a day, you can make a Shortcut on your iPhone and schedule it to run every day.

There's one here: https://www.icloud.com/shortcuts/64703a238056444cb8c2838aaaad7485

## How to use it

1. Build it and install it on your phone (instructions for that are out of scope here)
2. Grant Bluetooth access
3. Let the app find your H59
4. Grant writing Apple Health data for the types you want
5. If you already have data on the band, decide if you want to import it or not
6. Wear the band for a while then try **Sync now**
7. If it's not working, fix the code
8. Create a Shortcuts trigger if you want to be more assured it'll sync regularly
9. Hopefully don't even think about this app again, until some change from Apple means you have to rebuild/install it 

## About the code

The estimator is in [RestingRateEstimator.swift](BandCore/Sources/BandCore/RestingRateEstimator.swift).

Modify sleep stages and quantity units in [HealthWriter.swift](App/HealthWriter.swift) and import defaults in [SyncCoordinator.swift](App/SyncCoordinator.swift).

The [verification report](VERIFICATION.md) lists firmware assumptions and the remaining physical checks.

Have fun!

