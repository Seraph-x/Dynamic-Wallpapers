# Dynamic Wallpaper 1.1.3

Apple Silicon (arm64) · macOS 14.0 or later · build 8

## System wallpaper synchronization

Fixed **Sync System Wallpaper** reporting `SCStreamErrorDomain -3811` when macOS moved the wallpaper window away from its display. The app now looks up saved still images at the assigned display’s resolution. If a new image is needed, it restores the wallpaper window to that display before capturing it. Desktop wallpaper windows also opt out of full-screen tiling.

If macOS still cannot capture the window, Settings explains how to retry and retains the original system error in **Error Details**.

Playlist changes create the next player at the assigned display’s full size. Moving or resizing a display also cancels its old synchronization target immediately, including while another display is changing wallpapers.

## Installation

Quit the running app, then install the DMG or ZIP from [v1.1.3](https://github.com/Seraph-x/Dynamic-Wallpapers/releases/tag/v1.1.3). The release includes SHA-256 checksums and a verification report. The app uses an ad-hoc signature and ships without Apple notarization.

[简体中文](INSTALL-zh-Hans.md) · [English](INSTALL-en.md) · [日本語](INSTALL-ja.md) · [Français](INSTALL-fr.md) · [Español](INSTALL-es.md)
