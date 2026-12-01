//
//  SonoraApp.swift
//  Sonora
//
//  Created by Srikanth Rp on 25/11/26.
//

import SwiftUI
import SwiftData

@main
struct SonoraApp: App {
    var body: some Scene {
        WindowGroup {
            MainTabView()
        }
        .modelContainer(for: [Track.self, Playlist.self, PlaylistEntry.self, DriveSong.self])
    }
}
