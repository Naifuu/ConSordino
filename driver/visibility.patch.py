#!/usr/bin/env python3
"""
Applies ConSordino's dynamic-visibility patch to a BlackHole checkout.

Why a patch script rather than a .patch file: BlackHole.c moves between
releases, and anchored string replacement fails loudly on a mismatch instead of
silently applying to the wrong place.

WHAT IT DOES

The stock driver's hidden state is the compile-time constant kDevice_IsHidden.
This makes it dynamic, driven by the freshness of a heartbeat file that the
ConSordino app touches while it is running:

    visible   <=  /tmp/.consordino-visible modified within the last 6 seconds
    hidden    <=  file missing or stale

A heartbeat rather than a one-shot flag because the failure that matters is the
app dying, not the app quitting. If ConSordino crashes or is force-killed, no
cleanup code runs — but the file goes stale on its own, the device disappears,
and the user is never left with a dead "ConSordino" input selected in Meet that
silently records nothing.

A file rather than a custom CoreAudio property because the property route needs
matching edits in five places (HasProperty, IsPropertySettable,
GetPropertyDataSize, GetPropertyData, SetPropertyData) and gains nothing here:
the driver runs inside coreaudiod as root and only ever needs to READ this.

NOTE ON LICENSING: BlackHole is GPL-3.0, so anything built from this patch is
GPL-3.0 too. Its licence also forbids using the BlackHole name, logo or branding
on modified builds, which is why the build script renames everything.
"""

import sys
import pathlib

HEARTBEAT = "/tmp/.consordino-visible"
TIMEOUT_SEC = 6.0

GLOBALS = r'''
//	ConSordino: dynamic device visibility.
//
//	The device is hidden unless the ConSordino app is alive and has touched its
//	heartbeat file within kConSordino_TimeoutSec. Freshness rather than a flag
//	so that a crash or SIGKILL also hides the device -- no cleanup code has to
//	run for the user to avoid a dead input in their app's device picker.
#include <sys/stat.h>
#include <dispatch/dispatch.h>

#define kConSordino_HeartbeatPath   "%HEARTBEAT%"
#define kConSordino_TimeoutSec      %TIMEOUT%

static bool                         gConSordino_Visible                 = false;
static dispatch_source_t            gConSordino_Watchdog                = NULL;

static bool	ConSordino_HeartbeatIsFresh(void)
{
	struct stat theStat;
	if(stat(kConSordino_HeartbeatPath, &theStat) != 0)
	{
		return false;
	}
	//	st_mtime is Unix epoch; CFAbsoluteTime is 2001 epoch.
	CFAbsoluteTime theNow = CFAbsoluteTimeGetCurrent() + kCFAbsoluteTimeIntervalSince1970;
	return (theNow - (CFAbsoluteTime)theStat.st_mtime) < kConSordino_TimeoutSec;
}

static void	ConSordino_StartWatchdog(void)
{
	if(gConSordino_Watchdog != NULL)
	{
		return;
	}
	gConSordino_Watchdog = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
							dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0));
	dispatch_source_set_timer(gConSordino_Watchdog,
							  dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC),
							  NSEC_PER_SEC, NSEC_PER_SEC / 4);
	dispatch_source_set_event_handler(gConSordino_Watchdog, ^{
		bool theFresh = ConSordino_HeartbeatIsFresh();
		if(theFresh != gConSordino_Visible)
		{
			gConSordino_Visible = theFresh;
			//	Tell the HAL the device appeared or vanished, otherwise pickers
			//	keep showing the stale state until something else rescans.
			if(gPlugIn_Host != NULL)
			{
				AudioObjectPropertyAddress theAddress = {	kAudioDevicePropertyIsHidden,
															kAudioObjectPropertyScopeGlobal,
															kAudioObjectPropertyElementMain };
				gPlugIn_Host->PropertiesChanged(gPlugIn_Host, kObjectID_Device, 1, &theAddress);
			}
		}
	});
	dispatch_resume(gConSordino_Watchdog);
}

'''.replace("%HEARTBEAT%", HEARTBEAT).replace("%TIMEOUT%", str(TIMEOUT_SEC))


def patch(path: pathlib.Path) -> None:
    src = path.read_text()

    def sub(old: str, new: str, what: str) -> None:
        nonlocal src
        if src.count(old) != 1:
            sys.exit(f"patch failed: {what!r} matched {src.count(old)} times, expected 1")
        src = src.replace(old, new)

    # 1. Globals + watchdog, placed after the host ref they depend on.
    sub(
        "static AudioServerPlugInHostRef     gPlugIn_Host                        = NULL;",
        "static AudioServerPlugInHostRef     gPlugIn_Host                        = NULL;\n" + GLOBALS,
        "plugin host global",
    )

    # 2. Start the watchdog once the host ref exists.
    sub(
        "\t//\tstore the AudioServerPlugInHostRef\n\tgPlugIn_Host = inHost;",
        "\t//\tstore the AudioServerPlugInHostRef\n\tgPlugIn_Host = inHost;\n\n"
        "\t//\tConSordino: begin watching the heartbeat file.\n"
        "\tConSordino_StartWatchdog();",
        "Initialize host assignment",
    )

    # 3. Strip the remaining hardcoded vendor string. kManufacturer_Name is
    #    overridable with -D, but this one is baked in — and BlackHole's licence
    #    forbids modified builds carrying its branding.
    sub(
        '\t\t\t*((CFStringRef*)outData) = CFSTR("Existential Audio Inc.");',
        '\t\t\t//\tConSordino: upstream hardcodes its vendor here.\n'
        '\t\t\t*((CFStringRef*)outData) = CFSTR(kManufacturer_Name);',
        "hardcoded manufacturer",
    )

    # 4. The single read point: report live state instead of the constant.
    sub(
        "                    *((UInt32*)outData) = kDevice_IsHidden;",
        "                    //\tConSordino: was the compile-time kDevice_IsHidden.\n"
        "                    *((UInt32*)outData) = gConSordino_Visible ? 0 : 1;",
        "IsHidden read",
    )

    path.write_text(src)
    print(f"patched {path}")


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit("usage: visibility.patch.py <path/to/BlackHole.c>")
    patch(pathlib.Path(sys.argv[1]))
