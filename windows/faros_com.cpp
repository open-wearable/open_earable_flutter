#include <windows.h>
#include <cstdint>

namespace {
DWORD LastErrorOrFailure() {
  const DWORD error = GetLastError();
  return error != ERROR_SUCCESS ? error : ERROR_GEN_FAILURE;
}

// No other worker closes or uses the port concurrently. Completion (including
// an I/O failure) is observed before releasing the event and OVERLAPPED.
uint32_t Transfer(HANDLE port, uint8_t* buffer, uint32_t length,
                  uint32_t* count, bool write) {
  *count = 0;
  OVERLAPPED overlapped{};
  overlapped.hEvent = CreateEventW(nullptr, TRUE, FALSE, nullptr);
  if (!overlapped.hEvent) return LastErrorOrFailure();

  DWORD transferred = 0;
  const BOOL started = write
      ? WriteFile(port, buffer, length, nullptr, &overlapped)
      : ReadFile(port, buffer, length, nullptr, &overlapped);
  DWORD error = started ? ERROR_SUCCESS : LastErrorOrFailure();
  if (started || error == ERROR_IO_PENDING) {
    // COMMTIMEOUTS bounds the serial operation. This wait is on a Dart worker
    // isolate, never the UI. An outstanding request owns the buffer until here.
    if (GetOverlappedResult(port, &overlapped, &transferred, TRUE)) {
      error = ERROR_SUCCESS;
      *count = transferred;
    } else {
      error = LastErrorOrFailure();
    }
  }
  CloseHandle(overlapped.hEvent);
  return error;
}
}  // namespace

// Return the Win32 status by value, captured before any cleanup or Dart call.
// Open stage: 1=CreateFile, 2=GetCommState, 3=SetCommState, 4=SetCommTimeouts.
extern "C" __declspec(dllexport) uint32_t faros_com_open(
    const wchar_t* path, intptr_t* handle, uint32_t* stage) {
  *handle = -1;
  *stage = 1;
  HANDLE port = CreateFileW(path, GENERIC_READ | GENERIC_WRITE, 0, nullptr,
                            OPEN_EXISTING, FILE_FLAG_OVERLAPPED, nullptr);
  if (port == INVALID_HANDLE_VALUE) return LastErrorOrFailure();

  DCB dcb{};
  dcb.DCBlength = sizeof(dcb);
  *stage = 2;
  if (!GetCommState(port, &dcb)) {
    const DWORD error = LastErrorOrFailure();
    CloseHandle(port);
    return error;
  }

  // Retain the validated mode: 115200 8N1, DTR/RTS on, no flow control.
  dcb.BaudRate = CBR_115200;
  dcb.fBinary = TRUE;
  dcb.fParity = FALSE;
  dcb.fOutxCtsFlow = FALSE;
  dcb.fOutxDsrFlow = FALSE;
  dcb.fDtrControl = DTR_CONTROL_ENABLE;
  dcb.fDsrSensitivity = FALSE;
  dcb.fTXContinueOnXoff = FALSE;
  dcb.fOutX = FALSE;
  dcb.fInX = FALSE;
  dcb.fErrorChar = FALSE;
  dcb.fNull = FALSE;
  dcb.fRtsControl = RTS_CONTROL_ENABLE;
  dcb.fAbortOnError = FALSE;
  dcb.fDummy2 = 0;
  dcb.ByteSize = 8;
  dcb.Parity = NOPARITY;
  dcb.StopBits = ONESTOPBIT;
  dcb.XonChar = 0x11;
  dcb.XoffChar = 0x13;

  *stage = 3;
  if (!SetCommState(port, &dcb)) {
    const DWORD error = LastErrorOrFailure();
    CloseHandle(port);
    return error;
  }

  COMMTIMEOUTS timeouts{};
  timeouts.ReadTotalTimeoutConstant = 200;
  timeouts.WriteTotalTimeoutConstant = 2000;
  *stage = 4;
  if (!SetCommTimeouts(port, &timeouts)) {
    const DWORD error = LastErrorOrFailure();
    CloseHandle(port);
    return error;
  }
  // Existing behavior: best-effort discard of stale host buffers on open.
  PurgeComm(port, PURGE_RXABORT | PURGE_RXCLEAR | PURGE_TXABORT | PURGE_TXCLEAR);
  *handle = reinterpret_cast<intptr_t>(port);
  *stage = 0;
  return ERROR_SUCCESS;
}

extern "C" __declspec(dllexport) uint32_t faros_com_read(
    intptr_t handle, uint8_t* buffer, uint32_t length, uint32_t* count) {
  return Transfer(reinterpret_cast<HANDLE>(handle), buffer, length, count, false);
}

extern "C" __declspec(dllexport) uint32_t faros_com_write(
    intptr_t handle, uint8_t* buffer, uint32_t length, uint32_t* count) {
  return Transfer(reinterpret_cast<HANDLE>(handle), buffer, length, count, true);
}

extern "C" __declspec(dllexport) uint32_t faros_com_close(intptr_t handle) {
  return CloseHandle(reinterpret_cast<HANDLE>(handle))
      ? ERROR_SUCCESS : LastErrorOrFailure();
}
