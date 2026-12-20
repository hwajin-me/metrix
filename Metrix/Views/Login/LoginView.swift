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

import SwiftUI

/// The login flow that guides users through welcome, server selection, and sign-in.
///
/// New users are introduced to Matrix in everyday language, offered a curated list of
/// homeservers to create an account on, and can sign in via an OAuth browser flow.
/// Existing users can go directly to the sign-in form with their Matrix ID and password.
struct LoginView: View {
    @State private var step: LoginStep
    @State private var initialHint: AppActions.SignInHint?

    init(hint: AppActions.SignInHint? = nil) {
        _step = State(initialValue: hint == nil ? .welcome : .signIn)
        _initialHint = State(initialValue: hint)
    }

    /// The pages as the system's own navigation, with its back button.
    private var path: Binding<[LoginStep]> {
        Binding(
            get: { step == .welcome ? [] : [step] },
            set: { step = $0.last ?? .welcome }
        )
    }

    var body: some View {
        NavigationStack(path: path) {
            WelcomePage(step: $step)
                .loginPageChrome()
                .navigationDestination(for: LoginStep.self) { page in
                    Group {
                        switch page {
                        case .welcome: EmptyView()
                        case .pickServer: ServerPickerPage(step: $step)
                        case .signIn: SignInPage(step: $step, hint: initialHint)
                        }
                    }
                    .loginPageChrome()
                }
        }
    }
}

private extension View {
    /// One surface from the window's top edge to its bottom: no title, and no
    /// bar drawn behind the back button.
    func loginPageChrome() -> some View {
        background { LoginBackdrop() }
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #else
            .navigationTitle("")
            .toolbar(removing: .title)
            .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
            #endif
    }
}

#Preview {
    LoginView()
        .frame(width: 700, height: 580)
}

#Preview("Welcome") {
    WelcomePage(step: .constant(.welcome))
        .frame(width: 700, height: 580)
}

#Preview("Server Picker") {
    ServerPickerPage(step: .constant(.pickServer))
        .frame(width: 700, height: 580)
}

#Preview("Sign In") {
    SignInPage(step: .constant(.signIn))
        .frame(width: 700, height: 580)
}
