//
//  DynamicNotchControllable.swift
//  NotchKit — ivi's fork of DynamicNotchKit
//
//  Original by Kai Azim (DynamicNotchKit), 2025-04-20
//

import AppKit

@MainActor
protocol DynamicNotchControllable {
    func expand(on screen: NSScreen) async
    func compact(on screen: NSScreen) async
    func hide() async
}
