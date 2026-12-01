//
//  Item.swift
//  Sonora
//
//  Created by Srikanth Rp on 25/11/26.
//

import Foundation
import SwiftData

@Model
final class Item {
    var timestamp: Date
    
    init(timestamp: Date) {
        self.timestamp = timestamp
    }
}
