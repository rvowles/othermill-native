import 'dart:ffi';

import 'package:ffi/ffi.dart';

import 'machine_discovery.dart';

/// Read access to HKEY_LOCAL_MACHINE.
abstract interface class RegistryReader {
  List<String> subkeys(String path);

  /// The text values of a key, by name.
  Map<String, String> strings(String path);
}

/// Finds USB serial ports in the registry. It remembers every device that was
/// ever plugged in, so only ports that exist now are returned.
List<DiscoveredPort> windowsPorts([RegistryReader? registry]) {
  registry ??= WindowsRegistry();
  final present = registry.strings(r'HARDWARE\DEVICEMAP\SERIALCOMM').values.toSet();
  if (present.isEmpty) return const [];
  return [..._usbPorts(registry, present), ..._ftdiPorts(registry, present)];
}

const _enum = r'SYSTEM\CurrentControlSet\Enum';

/// `USB\VID_1D50&PID_606D&MI_00\<id>` for each interface of a device, and
/// `USB\VID_1D50&PID_606D\<serial number>` for the device itself. The device's
/// ParentIdPrefix is the start of its interfaces' ids.
Iterable<DiscoveredPort> _usbPorts(RegistryReader registry, Set<String> present) sync* {
  final pattern = RegExp(
    r'^VID_([0-9A-F]{4})&PID_([0-9A-F]{4})(?:&MI_([0-9A-F]{2}))?$',
    caseSensitive: false,
  );
  for (final key in registry.subkeys('$_enum\\USB')) {
    final match = pattern.firstMatch(key);
    if (match == null) continue;
    final vendor = int.parse(match[1]!, radix: 16), product = int.parse(match[2]!, radix: 16);
    if (TinyGType.fromUsb(vendor, product, '') == null) continue;
    for (final id in registry.subkeys('$_enum\\USB\\$key')) {
      final path = registry.strings('$_enum\\USB\\$key\\$id\\Device Parameters')['PortName'];
      if (path == null || !present.contains(path)) continue;
      var serial = id;
      if (match[3] != null) {
        final device = 'VID_${match[1]}&PID_${match[2]}';
        serial = registry.subkeys('$_enum\\USB\\$device').firstWhere((s) {
          final prefix = registry.strings('$_enum\\USB\\$device\\$s')['ParentIdPrefix'];
          return prefix != null && id.toUpperCase().startsWith('${prefix.toUpperCase()}&');
        }, orElse: () => '');
        if (serial.isEmpty) continue; // its ports could not be told from another mill's
      }
      yield DiscoveredPort(
        path: path,
        vendorId: vendor,
        productId: product,
        interfaceNumber: match[3] == null ? null : int.parse(match[3]!, radix: 16),
        // Windows makes up an id with & in it for a device without a number.
        serialNumber: serial.contains('&') ? '' : serial,
        location: serial,
      );
    }
  }
}

/// FTDI's own driver: `FTDIBUS\VID_0403+PID_6015+<serial number>A\0000`.
Iterable<DiscoveredPort> _ftdiPorts(RegistryReader registry, Set<String> present) sync* {
  final pattern = RegExp(r'^VID_0403\+PID_([0-9A-F]{4})\+(.*?)A?$', caseSensitive: false);
  for (final key in registry.subkeys('$_enum\\FTDIBUS')) {
    final match = pattern.firstMatch(key);
    if (match == null) continue;
    for (final id in registry.subkeys('$_enum\\FTDIBUS\\$key')) {
      final path = registry.strings('$_enum\\FTDIBUS\\$key\\$id\\Device Parameters')['PortName'];
      if (path == null || !present.contains(path)) continue;
      final product = int.parse(match[1]!, radix: 16);
      yield DiscoveredPort(
        path: path,
        vendorId: 0x0403,
        productId: product,
        serialNumber: match[2]!,
        location: '$key\\$id',
        // The registry has no chip name. 6015 is the FT-X family.
        description: product == 0x6015 ? 'FT230X' : '',
      );
    }
  }
}

class WindowsRegistry implements RegistryReader {
  static final _advapi = DynamicLibrary.open('advapi32.dll');
  static final _openKey = _advapi
      .lookupFunction<
        Int32 Function(IntPtr, Pointer<Utf16>, Uint32, Uint32, Pointer<IntPtr>),
        int Function(int, Pointer<Utf16>, int, int, Pointer<IntPtr>)
      >('RegOpenKeyExW');
  static final _closeKey = _advapi.lookupFunction<Int32 Function(IntPtr), int Function(int)>(
    'RegCloseKey',
  );
  static final _enumKey = _advapi
      .lookupFunction<
        Int32 Function(
          IntPtr,
          Uint32,
          Pointer<Utf16>,
          Pointer<Uint32>,
          Pointer<Void>,
          Pointer<Void>,
          Pointer<Void>,
          Pointer<Void>,
        ),
        int Function(
          int,
          int,
          Pointer<Utf16>,
          Pointer<Uint32>,
          Pointer<Void>,
          Pointer<Void>,
          Pointer<Void>,
          Pointer<Void>,
        )
      >('RegEnumKeyExW');
  static final _enumValue = _advapi
      .lookupFunction<
        Int32 Function(
          IntPtr,
          Uint32,
          Pointer<Utf16>,
          Pointer<Uint32>,
          Pointer<Void>,
          Pointer<Uint32>,
          Pointer<Uint8>,
          Pointer<Uint32>,
        ),
        int Function(
          int,
          int,
          Pointer<Utf16>,
          Pointer<Uint32>,
          Pointer<Void>,
          Pointer<Uint32>,
          Pointer<Uint8>,
          Pointer<Uint32>,
        )
      >('RegEnumValueW');

  static const _localMachine = 0x80000002, _read = 0x20019;
  static const _success = 0, _noMoreItems = 259;
  static const _string = 1;
  static const _maxName = 16384;

  void _withKey(String path, void Function(int key, Arena arena) body) => using((arena) {
    final key = arena<IntPtr>();
    // A predefined handle is a sign-extended 32-bit number.
    final root = _localMachine.toSigned(32);
    if (_openKey(root, path.toNativeUtf16(allocator: arena), 0, _read, key) != _success) return;
    try {
      body(key.value, arena);
    } finally {
      _closeKey(key.value);
    }
  });

  @override
  List<String> subkeys(String path) {
    final names = <String>[];
    _withKey(path, (key, arena) {
      final name = arena<Uint16>(_maxName).cast<Utf16>();
      final length = arena<Uint32>();
      for (var i = 0; ; i++) {
        length.value = _maxName;
        final result = _enumKey(key, i, name, length, nullptr, nullptr, nullptr, nullptr);
        if (result == _noMoreItems) break;
        if (result != _success) break;
        names.add(name.toDartString(length: length.value));
      }
    });
    return names;
  }

  @override
  Map<String, String> strings(String path) {
    final values = <String, String>{};
    _withKey(path, (key, arena) {
      const maxData = 4096;
      final name = arena<Uint16>(_maxName).cast<Utf16>();
      final data = arena<Uint8>(maxData);
      final length = arena<Uint32>(), type = arena<Uint32>(), size = arena<Uint32>();
      const moreData = 234;
      for (var i = 0; ; i++) {
        length.value = _maxName;
        size.value = maxData;
        final result = _enumValue(key, i, name, length, nullptr, type, data, size);
        if (result == moreData) continue; // longer than anything looked for here
        if (result != _success) break;
        if (type.value != _string) continue;
        final text = data.cast<Utf16>().toDartString(length: size.value ~/ 2);
        values[name.toDartString(length: length.value)] = text.split('\x00').first;
      }
    });
    return values;
  }
}
