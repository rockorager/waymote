# Set up VA-API hardware encoding on Intel

`waymote-streamd` encodes H.264 on the GPU through VA-API (Intel Quick Sync
Video) when the host supports it. Otherwise it uses its software encoder.
Both produce the same stream, so browsers need no change.

Building Waymote needs no libva headers. streamd loads libva at run time.

## Performance on Meteor Lake

On a Core Ultra 5 125H (Meteor Lake), hardware encoding uses about a quarter
of the CPU time of software encoding:

| Resolution | Software encoder | VA-API encoder |
| --- | --- | --- |
| 1280x720 | 65% | 14% |
| 1920x1080 | 101% | 25% |
| 2560x1440 | 138% | 36% |

Values are the CPU time of the `waymote-streamd` process, as a percentage of
one core. Each run streams a full-screen terminal that scrolls continuously,
at 60 FPS and 8000 kbps. Both encoders deliver the same frame rate. Values
above 100% use more than one core.

## Step 1: Check your platform

Find your GPU:

```sh
lspci -nn | grep -Ei 'vga|display'
```

streamd needs H.264 encode and GPU colour conversion. Debian-based
distributions ship two builds of the Intel media driver:

- The full-feature build, `intel-media-va-driver-non-free`, works on every
  platform below.
- The free-kernel build, `intel-media-va-driver`, works only on Ice Lake
  and newer.

Other distributions name the full-feature build `intel-media-driver`.
Platform support comes from the
[Intel Media Driver README](https://github.com/intel/media-driver#supported-platforms).

| Platform | Products | Driver build |
| --- | --- | --- |
| BDW | Broadwell, 5th Gen Core | Full-feature |
| SKL | Skylake, 6th Gen Core | Full-feature |
| BXTx | Apollo Lake, Gemini Lake, Broxton | Full-feature |
| KBLx | Kaby Lake, Coffee Lake, Whiskey Lake, Comet Lake, Amber Lake (7th to 10th Gen Core) | Full-feature |
| ICL | Ice Lake, 10th Gen Core with Iris Plus | Either |
| JSL, EHL | Jasper Lake, Elkhart Lake | Either |
| TGLx | Tiger Lake, Rocket Lake, Alder Lake (incl. N100), Raptor Lake (11th to 14th Gen Core) | Either |
| DG1, SG1 | Iris Xe MAX, Server GPU SG1 | Either |
| DG2, ATSM | Arc A-series, Data Center GPU Flex | Either |
| MTLx | Meteor Lake, Arrow Lake (Core Ultra Series 1, 200S, 200H) | Either |
| LNL | Lunar Lake (Core Ultra 200V) | Either |
| BMG | Arc B-series | Either |
| PTL | Panther Lake (Core Ultra Series 3) | Either |
| NVL | Nova Lake | Either |
| CRI | Crescent Island | Either |

Newer platforms need a recent driver and kernel. If `vainfo` fails in step
4 on a new GPU, use a newer distribution release or Intel's packages.

## Step 2: Install the driver

Open the section for your distribution.

<details>
<summary>Ubuntu</summary>

Use the Ubuntu archive by default. Use Intel's PPA instead when either of
these applies:

- The GPU is Lunar Lake, Battlemage, Panther Lake or newer, and the host
  runs Ubuntu 24.04.
- `vainfo` in step 4 fails or lists no H.264 encode entrypoint with the
  archive driver.

The PPA is for Ubuntu 24.04 and 26.04 only. On 24.04, the newer platforms
also need the HWE kernel.

**Ubuntu archive:** the full-feature build is in the `multiverse` component.

```sh
sudo add-apt-repository multiverse
sudo apt update
sudo apt install intel-media-va-driver-non-free libva2 libva-drm2 vainfo
```

**Intel PPA:** the PPA replaces the archive packages with newer versions.

```sh
sudo add-apt-repository -y ppa:kobuk-team/intel-graphics
sudo apt update
sudo apt install intel-media-va-driver-non-free libva2 libva-drm2 vainfo
```

</details>

<details>
<summary>Debian</summary>

The full-feature build is in the `non-free` component. Add `non-free` to the
`Components` line in `/etc/apt/sources.list.d/debian.sources`, or to each
line of `/etc/apt/sources.list`. Then install:

```sh
sudo apt update
sudo apt install intel-media-va-driver-non-free libva2 libva-drm2 vainfo
```

</details>

<details>
<summary>Fedora</summary>

Fedora ships the free-kernel build as `libva-intel-media-driver`. RPM Fusion
nonfree has the full-feature build:

```sh
sudo dnf install \
  https://mirrors.rpmfusion.org/nonfree/fedora/rpmfusion-nonfree-release-$(rpm -E %fedora).noarch.rpm
sudo dnf swap libva-intel-media-driver intel-media-driver --allowerasing
sudo dnf install libva libva-utils
```

</details>

<details>
<summary>RHEL</summary>

Add Intel's package repository with the
[Intel GPU installation guide](https://dgpu-docs.intel.com/driver/installation.html),
then install:

```sh
sudo dnf install intel-media-driver libva libva-utils
```

</details>

<details>
<summary>SUSE Linux Enterprise and openSUSE</summary>

On SLES, add Intel's package repository with the
[Intel GPU installation guide](https://dgpu-docs.intel.com/driver/installation.html)
first. openSUSE has the driver in its own repositories. Then install:

```sh
sudo zypper install intel-media-driver libva-utils
```

</details>

<details>
<summary>Arch Linux</summary>

```sh
sudo pacman -S intel-media-driver libva libva-utils
```

</details>

## Step 3: Grant access to the render node

Add the user that runs `waymote-streamd` to the `render` group:

```sh
sudo usermod -aG render "$USER"
```

Then reboot. The new group applies only to new logins, and the systemd user
manager keeps its old groups until it restarts.

Users of an active local desktop session already have access through a
logind ACL. Headless hosts, system services and lingering `systemd --user`
services need the group.

<details>
<summary>Containers</summary>

Pass the render node into the container, and add the group that owns it on
the host:

```sh
docker run --device /dev/dri/renderD128 \
  --group-add "$(stat -c %g /dev/dri/renderD128)" ...
```

Install the driver and libva packages inside the container image.

</details>

## Step 4: Verify the driver

Run as the user that runs streamd:

```sh
vainfo --display drm --device /dev/dri/renderD128
```

The output must name the iHD driver and list these profiles:

```text
vainfo: Driver version: Intel iHD driver for Intel(R) Gen Graphics - ...
      VAProfileNone                   :	VAEntrypointVideoProc
      VAProfileH264ConstrainedBaseline:	VAEntrypointEncSlice
```

Some platforms list `VAEntrypointEncSliceLP` instead of, or with,
`VAEntrypointEncSlice`. streamd prefers the low-power entrypoint.

On hosts with more than one GPU, the Intel GPU can be `renderD129` or later.
Check `ls -l /dev/dri/by-path/`. streamd probes `renderD128` to `renderD135`
and uses the first node that can encode.

## Troubleshooting

If VA-API is unavailable, streamd uses the software encoder and logs why:

```text
info(vaapi_encoder): /dev/dri/renderD128 cannot encode: VaInitializeFailed
info(video_encoder): vaapi encoder unavailable (NoVaapiDevice); trying the next
info(video_encoder): capturing 2320x1664 at 30 FPS and 2000 kbps with the software encoder
```

| Reason | Fix |
| --- | --- |
| `LibvaUnavailable` | Install `libva2` and `libva-drm2` (step 2). |
| `NoVaapiDevice` with no `cannot encode` line | No render node opened. Check the `render` group (step 3). |
| `cannot encode: VaInitializeFailed` | The driver did not load. Check `vainfo` (step 4). |
| `cannot encode: VaDriverUnsupported` | The node's driver is not iHD. streamd encodes only with iHD; set `LIBVA_DRIVER_NAME=iHD` on Intel GPUs that load another driver. |
| `cannot encode` with another error | The driver lacks H.264 encode or colour conversion. Install the full-feature build (step 2). |

A GPU encoder that fails during a session is disabled for later sessions of
the same streamd process.

Environment variables for `waymote-streamd`:

| Variable | Effect |
| --- | --- |
| `WAYMOTE_VIDEO_ENCODER=auto` | Default. Try VA-API, then software. |
| `WAYMOTE_VIDEO_ENCODER=vaapi` | Try VA-API, then software. |
| `WAYMOTE_VIDEO_ENCODER=software` | Use only the software encoder. |
| `LIBVA_DRIVER_NAME=iHD` | Force the iHD driver when `vainfo` reports another driver. |

streamd logs a warning for an unknown `WAYMOTE_VIDEO_ENCODER` value and tries
every encoder.
