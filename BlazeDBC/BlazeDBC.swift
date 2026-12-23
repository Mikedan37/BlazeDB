//
//  BlazeDBC.swift
//  BlazeDBC
//
//  Stable C ABI exports. Thin wrapper over BlazeDBClient byte KV.
//

import Foundation
import BlazeDBCore

#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

final class BlazeDBCBox {
    let client: BlazeDBClient
    let callsInProgress = DispatchGroup()
    init(client: BlazeDBClient) {
        self.client = client
    }
}

// Open handles by value. The lock is never held during a call into the engine.
private let registryLock = NSLock()
nonisolated(unsafe) private var openBoxes: [UInt: BlazeDBCBox] = [:]  // guarded by registryLock
// Not 1: a runtime that scans pointers, such as Go's, aborts on a pointer value below 4096.
nonisolated(unsafe) private var nextHandleValue: UInt = 0x10000  // guarded by registryLock

/// The box behind an open handle, or nil if the handle is NULL, closed or was never issued.
/// The caller must leave the box's `callsInProgress` when its call ends: close waits for it.
func beginCall(on db: OpaquePointer?) -> BlazeDBCBox? {
    registryLock.lock()
    defer { registryLock.unlock() }
    guard let box = openBoxes[UInt(bitPattern: db)] else { return nil }
    box.callsInProgress.enter()
    return box
}

private func mapError(_ error: Error) -> Int32 {
    if let blaze = error as? BlazeDBError {
        switch blaze {
        case .recordNotFound:
            return 1 // BLAZEDB_NOT_FOUND
        case .corruptedData, .invalidData:
            return 3 // BLAZEDB_CORRUPT
        case .invalidInput, .passwordTooWeak:
            return 4 // BLAZEDB_INVALID_ARGUMENT
        case .passwordMismatch:
            return 5 // BLAZEDB_AUTH_FAILED
        case .diskFull, .permissionDenied, .databaseLocked, .concurrentProcessAccessNotSupported:
            return 2 // BLAZEDB_IO_ERROR
        default:
            return 6 // BLAZEDB_INTERNAL_ERROR
        }
    }
    let ns = error as NSError
    if ns.domain == NSCocoaErrorDomain {
        return 2
    }
    return 6
}

private func cString(_ ptr: UnsafePointer<CChar>?) -> String? {
    guard let ptr else { return nil }
    return String(cString: ptr)
}

@_cdecl("blazedb_open")
public func blazedb_open(
    _ path: UnsafePointer<CChar>?,
    _ password: UnsafePointer<CChar>?
) -> OpaquePointer? {
    guard let pathStr = cString(path), !pathStr.isEmpty else { return nil }
    guard let pass = cString(password), !pass.isEmpty else { return nil }
    do {
        let url = URL(fileURLWithPath: pathStr)
        let client = try BlazeDBClient.open(at: url, password: pass)
        registryLock.lock()
        defer { registryLock.unlock() }
        let handleValue = nextHandleValue
        nextHandleValue += 1
        openBoxes[handleValue] = BlazeDBCBox(client: client)
        return OpaquePointer(bitPattern: handleValue)
    } catch {
        return nil
    }
}

@_cdecl("blazedb_last_error")
public func blazedb_last_error() -> Int32 {
    0
}

@_cdecl("blazedb_last_error_message")
public func blazedb_last_error_message() -> UnsafePointer<CChar> {
    UnsafeRawPointer(("" as StaticString).utf8Start).assumingMemoryBound(to: CChar.self)
}

@_cdecl("blazedb_close")
public func blazedb_close(_ db: OpaquePointer?) {
    registryLock.lock()
    let removedBox = openBoxes.removeValue(forKey: UInt(bitPattern: db))
    registryLock.unlock()
    guard let box = removedBox else { return }
    // No call can enter once the entry is gone, so this covers every call in progress.
    box.callsInProgress.wait()
    try? box.client.close()
}

@_cdecl("blazedb_put")
public func blazedb_put(
    _ db: OpaquePointer?,
    _ key: UnsafePointer<CChar>?,
    _ data: UnsafeRawPointer?,
    _ length: Int
) -> Int32 {
    guard let box = beginCall(on: db) else { return 4 }
    defer { box.callsInProgress.leave() }
    guard let keyStr = cString(key), !keyStr.isEmpty else { return 4 }
    guard length >= 0 else { return 4 }
    let bytes: Data
    if length == 0 {
        bytes = Data()
    } else {
        guard let data else { return 4 }
        bytes = Data(bytes: data, count: length)
    }
    do {
        try box.client.put(key: keyStr, value: bytes)
        return 0
    } catch {
        return mapError(error)
    }
}

@_cdecl("blazedb_get")
public func blazedb_get(
    _ db: OpaquePointer?,
    _ key: UnsafePointer<CChar>?,
    _ outData: UnsafeMutablePointer<UnsafeMutableRawPointer?>?,
    _ outLength: UnsafeMutablePointer<Int>?
) -> Int32 {
    func clearOut() {
        outData?.pointee = nil
        outLength?.pointee = 0
    }

    guard let box = beginCall(on: db) else {
        clearOut()
        return 4
    }
    defer { box.callsInProgress.leave() }
    guard let keyStr = cString(key), !keyStr.isEmpty else {
        clearOut()
        return 4
    }
    guard outData != nil, outLength != nil else {
        return 4
    }

    do {
        guard let payload = try box.client.get(key: keyStr) else {
            clearOut()
            return 1 // NOT_FOUND
        }
        let count = payload.count
        if count == 0 {
            // Distinguish empty value from missing: allocate a zero-size buffer via malloc(1)
            // and report length 0, or use a non-NULL sentinel. Prefer malloc(0)/empty Data:
            // many platforms return non-NULL from malloc(0); use malloc(1) and length 0.
            guard let buf = malloc(1) else {
                clearOut()
                return 6
            }
            outData?.pointee = buf
            outLength?.pointee = 0
            return 0
        }
        guard let buf = malloc(count) else {
            clearOut()
            return 6
        }
        payload.copyBytes(to: buf.assumingMemoryBound(to: UInt8.self), count: count)
        outData?.pointee = buf
        outLength?.pointee = count
        return 0
    } catch {
        clearOut()
        return mapError(error)
    }
}

@_cdecl("blazedb_delete")
public func blazedb_delete(
    _ db: OpaquePointer?,
    _ key: UnsafePointer<CChar>?
) -> Int32 {
    guard let box = beginCall(on: db) else { return 4 }
    defer { box.callsInProgress.leave() }
    guard let keyStr = cString(key), !keyStr.isEmpty else { return 4 }
    do {
        try box.client.delete(key: keyStr)
        return 0
    } catch {
        return mapError(error)
    }
}

@_cdecl("blazedb_free")
public func blazedb_free(_ ptr: UnsafeMutableRawPointer?) {
    guard let ptr else { return }
    free(ptr)
}
