// Copyright 2026 Link Dupont
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

import CoreGraphics

/// The corner radii shared across the app, always drawn `.continuous`, so
/// nested and neighbouring shapes agree.
enum Radius {
    /// Chips, thumbnails, small controls and highlights.
    static let small: CGFloat = 8
    /// Rows, fields and cards inside a panel.
    static let medium: CGFloat = 12
    /// Cards and panels.
    static let large: CGFloat = 16
    /// Sheets, popovers and previews.
    static let extraLarge: CGFloat = 22
}
