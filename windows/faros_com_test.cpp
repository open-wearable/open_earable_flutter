#include <windows.h>
#include <cstdint>
#include <iostream>
#include <string>
#include <thread>

extern "C" __declspec(dllimport) uint32_t faros_com_read(
    intptr_t, uint8_t*, uint32_t, uint32_t*);
extern "C" __declspec(dllimport) uint32_t faros_com_write(
    intptr_t, uint8_t*, uint32_t, uint32_t*);
extern "C" __declspec(dllimport) uint32_t faros_com_open(
    const wchar_t*, intptr_t*, uint32_t*);

int main() {
  // A guaranteed absent COM-style path tests capture before any Dart boundary.
  intptr_t missing = 0;
  uint32_t stage = 0;
  const std::wstring absent = L"\\\\.\\OpenEarableMissingDevice_" +
                              std::to_wstring(GetCurrentProcessId());
  if (!faros_com_open(absent.c_str(), &missing, &stage) ||
      missing != -1 || stage != 1) return 1;

  // A local named pipe exercises the same OVERLAPPED read/write implementation
  // with a delayed producer; no Bluetooth device or COM driver required.
  const std::wstring name = L"\\\\.\\pipe\\OpenEarableFarosTest_" +
                            std::to_wstring(GetCurrentProcessId());
  HANDLE server = CreateNamedPipeW(name.c_str(),
      PIPE_ACCESS_DUPLEX | FILE_FLAG_OVERLAPPED,
      PIPE_TYPE_BYTE | PIPE_READMODE_BYTE | PIPE_WAIT,
      1, 4096, 4096, 0, nullptr);
  if (server == INVALID_HANDLE_VALUE) return 2;
  HANDLE client = CreateFileW(name.c_str(), GENERIC_READ | GENERIC_WRITE,
      0, nullptr, OPEN_EXISTING, 0, nullptr);
  if (client == INVALID_HANDLE_VALUE) {
    CloseHandle(server);
    return 3;
  }
  OVERLAPPED connect{};
  connect.hEvent = CreateEventW(nullptr, TRUE, FALSE, nullptr);
  if (!connect.hEvent) return 4;
  if (!ConnectNamedPipe(server, &connect)) {
    const DWORD error = GetLastError();
    if (error == ERROR_IO_PENDING) {
      DWORD ignored = 0;
      if (!GetOverlappedResult(server, &connect, &ignored, TRUE)) return 5;
    } else if (error != ERROR_PIPE_CONNECTED) return 6;
  }
  CloseHandle(connect.hEvent);

  bool sent = false;
  std::thread producer([&] {
    Sleep(100);
    const uint8_t data[] = {0x4d, 0x45, 0x50};
    DWORD count = 0;
    sent = WriteFile(client, data, sizeof(data), &count, nullptr) &&
           count == sizeof(data);
    if (!sent) DisconnectNamedPipe(server);
  });
  uint8_t read_buffer[3]{};
  uint32_t count = 0;
  const auto handle = reinterpret_cast<intptr_t>(server);
  const uint32_t status = faros_com_read(handle, read_buffer, 3, &count);
  producer.join();
  if (status || !sent || count != 3 || read_buffer[0] != 0x4d ||
      read_buffer[1] != 0x45 || read_buffer[2] != 0x50) {
    std::cerr << "Delayed read failed, status=" << status << "\n";
    return 7;
  }

  uint8_t reply[] = {0x12, 0x34};
  if (faros_com_write(handle, reply, 2, &count) || count != 2) return 8;
  uint8_t received[2]{};
  DWORD received_count = 0;
  if (!ReadFile(client, received, 2, &received_count, nullptr) ||
      received_count != 2 || received[0] != 0x12 || received[1] != 0x34) return 9;

  CloseHandle(client);
  const uint32_t failure = faros_com_read(handle, read_buffer, 3, &count);
  CloseHandle(server);
  if (!failure || count != 0) return 10;
  std::cout << "Native delayed read, write and error capture passed.\n";
  return 0;
}
