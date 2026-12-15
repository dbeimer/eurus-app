//
//  eurusApp.swift
//  eurus
//
//  Eurus iOS client.
//

import SwiftUI

@main
struct eurusApp: App {
    init() {
        LiveKitConfig.registerDefaults()
        AirPodsMute.observe()  // al arrancar, para toda la vida de la app
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}
