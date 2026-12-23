import SwiftUI
import UIKit

struct ContentView: View {
    @StateObject private var vm = LoginViewModel()
    @State private var copied = false

    var body: some View {
        NavigationStack {
            Form {
                if let fileURL = vm.blobFileURL, let blob = vm.blobText {
                    Section("Готово") {
                        Label("Бесплатный сертификат Apple выпущен", systemImage: "checkmark.seal.fill")
                            .foregroundStyle(.green)

                        ShareLink(item: fileURL) {
                            Label("Отправить файл в @appsavedbot", systemImage: "paperplane.fill")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)

                        Button {
                            UIPasteboard.general.string = blob
                            copied = true
                            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                                copied = false
                            }
                        } label: {
                            Label(copied ? "Скопировано ✓" : "Скопировать текстом", systemImage: "doc.on.doc")
                                .frame(maxWidth: .infinity)
                        }
                    }

                    Section {
                        Text("Нажмите «Отправить файл в @appsavedbot», выберите Telegram → @appsavedbot. Бот автоматически подключит ваш сертификат и удалит файл из чата.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Section {
                        TextField("Apple ID (email)", text: $vm.appleId)
                            .textContentType(.username)
                            .keyboardType(.emailAddress)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()

                        SecureField("Пароль", text: $vm.password)
                            .textContentType(.password)

                        TextField("UDID iPhone (если ещё не зарегистрирован)", text: $vm.udid)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()

                        Picker("Anisette-сервер", selection: $vm.selectedServerIndex) {
                            ForEach(0..<vm.anisetteServers.count, id: \.self) { idx in
                                Text(vm.anisetteServers[idx].host ?? "Server \(idx + 1)").tag(idx)
                            }
                        }
                    } header: {
                        Text("Вход в Apple ID")
                    } footer: {
                        Text("Пароль отправляется напрямую в Apple для выпуска бесплатного сертификата разработчика на 7 дней.")
                    }

                    Section {
                        Button {
                            Task { await vm.startLogin() }
                        } label: {
                            if vm.isBusy {
                                HStack(spacing: 10) {
                                    ProgressView()
                                    Text(vm.statusText.isEmpty ? "Выполняем вход…" : vm.statusText)
                                }
                                .frame(maxWidth: .infinity)
                            } else {
                                Text("Войти и получить сертификат")
                                    .frame(maxWidth: .infinity)
                                    .fontWeight(.semibold)
                            }
                        }
                        .disabled(vm.isBusy)
                    }

                    if !vm.errorText.isEmpty {
                        Section {
                            Text(vm.errorText)
                                .foregroundStyle(.red)
                                .font(.footnote)
                        }
                    }
                }
            }
            .navigationTitle("IpaStore Вход")
            .sheet(isPresented: $vm.needsTwoFactor) {
                NavigationStack {
                    Form {
                        Section {
                            Text(vm.twoFactorPrompt)
                                .font(.subheadline)
                            TextField("6-значный код", text: $vm.twoFactorCode)
                                .keyboardType(.numberPad)
                        }
                        Section {
                            Button("Подтвердить") {
                                vm.submitTwoFactor()
                            }
                            .disabled(vm.twoFactorCode.trimmingCharacters(in: .whitespaces).count < 6)
                        }
                    }
                    .navigationTitle("Код 2FA")
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Отмена") { vm.cancelTwoFactor() }
                        }
                    }
                }
                .presentationDetents([.medium])
            }
        }
    }
}
