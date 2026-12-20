// Copyright 2026 Denis Florent Media Group SRL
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

import Testing

@testable import Metrix

/// The sign-in page asks a server what it offers only once its name is whole.
struct SignInServerTests {

    @Test(arguments: ["matrix.org", "example.co.uk", "localhost", "localhost:8008",
                      "http://10.0.0.2:8008", "https://matrix.example.org/", "[::1]:8448", "[::1]"])
    func wholeServersAreAsked(_ server: String) {
        #expect(SignInPage.looksComplete(server))
    }

    @Test(arguments: ["matrix", "matrix.o", "matrix.", "http:", "http://", "localhost:", "local",
                      "matrix.org:80a", "[::1", "[::1]:", "10.0.0"])
    func halfTypedServersAreNot(_ server: String) {
        #expect(!SignInPage.looksComplete(server))
    }
}
