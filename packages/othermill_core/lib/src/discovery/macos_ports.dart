import 'dart:ffi';

import 'package:ffi/ffi.dart';

import 'machine_discovery.dart';

/// Finds serial ports in the I/O registry.
List<DiscoveredPort> macosPorts() => using((arena) {
  final io = _IOKit(arena);
  final ports = <DiscoveredPort>[];
  final iterator = arena<Uint32>();
  // This takes over the dictionary.
  if (io.matchingServices(
        0,
        io.matching('IOSerialBSDClient'.toNativeUtf8(allocator: arena)),
        iterator,
      ) !=
      0) {
    return ports;
  }
  for (var service = io.next(iterator.value); service != 0; service = io.next(iterator.value)) {
    final path = io.string(service, 'IOCalloutDevice');
    final vendor = io.integer(service, 'idVendor'), product = io.integer(service, 'idProduct');
    if (path != null && vendor != null && product != null) {
      ports.add(
        DiscoveredPort(
          path: path,
          vendorId: vendor,
          productId: product,
          interfaceNumber: io.integer(service, 'bInterfaceNumber'),
          serialNumber: io.string(service, 'USB Serial Number') ?? '',
          productName: io.string(service, 'USB Product Name') ?? '',
          location: '${io.integer(service, 'locationID') ?? 0}',
          description: io.path(service),
        ),
      );
    }
    io.release(service);
  }
  io.release(iterator.value);
  return ports;
});

class _IOKit {
  final Arena _arena;
  _IOKit(this._arena);

  static final _io = DynamicLibrary.open('/System/Library/Frameworks/IOKit.framework/IOKit');
  static final _cf = DynamicLibrary.open(
    '/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation',
  );

  final matching = _io
      .lookupFunction<Pointer<Void> Function(Pointer<Utf8>), Pointer<Void> Function(Pointer<Utf8>)>(
        'IOServiceMatching',
      );
  final matchingServices = _io
      .lookupFunction<
        Int32 Function(Uint32, Pointer<Void>, Pointer<Uint32>),
        int Function(int, Pointer<Void>, Pointer<Uint32>)
      >('IOServiceGetMatchingServices');
  final next = _io.lookupFunction<Uint32 Function(Uint32), int Function(int)>('IOIteratorNext');
  final release = _io.lookupFunction<Int32 Function(Uint32), int Function(int)>('IOObjectRelease');
  final _path = _io
      .lookupFunction<
        Int32 Function(Uint32, Pointer<Utf8>, Pointer<Utf8>),
        int Function(int, Pointer<Utf8>, Pointer<Utf8>)
      >('IORegistryEntryGetPath');
  final _search = _io
      .lookupFunction<
        Pointer<Void> Function(Uint32, Pointer<Utf8>, Pointer<Void>, Pointer<Void>, Uint32),
        Pointer<Void> Function(int, Pointer<Utf8>, Pointer<Void>, Pointer<Void>, int)
      >('IORegistryEntrySearchCFProperty');

  final _createString = _cf
      .lookupFunction<
        Pointer<Void> Function(Pointer<Void>, Pointer<Utf8>, Uint32),
        Pointer<Void> Function(Pointer<Void>, Pointer<Utf8>, int)
      >('CFStringCreateWithCString');
  final _getString = _cf
      .lookupFunction<
        Uint8 Function(Pointer<Void>, Pointer<Utf8>, IntPtr, Uint32),
        int Function(Pointer<Void>, Pointer<Utf8>, int, int)
      >('CFStringGetCString');
  final _getNumber = _cf
      .lookupFunction<
        Uint8 Function(Pointer<Void>, IntPtr, Pointer<Int64>),
        int Function(Pointer<Void>, int, Pointer<Int64>)
      >('CFNumberGetValue');
  final _typeOf = _cf.lookupFunction<UintPtr Function(Pointer<Void>), int Function(Pointer<Void>)>(
    'CFGetTypeID',
  );
  final _stringType = _cf.lookupFunction<UintPtr Function(), int Function()>('CFStringGetTypeID')();
  final _numberType = _cf.lookupFunction<UintPtr Function(), int Function()>('CFNumberGetTypeID')();
  final _releaseValue = _cf
      .lookupFunction<Void Function(Pointer<Void>), void Function(Pointer<Void>)>('CFRelease');

  static const _utf8 = 0x08000100, _int64 = 4;
  static const _throughParents = 3; // kIORegistryIterateRecursively | kIORegistryIterateParents

  late final _servicePlane = 'IOService'.toNativeUtf8(allocator: _arena);

  /// Reads [key] from [service], or from the nearest parent that has it.
  T? _property<T>(int service, String key, int type, T? Function(Pointer<Void>) read) {
    final name = _createString(nullptr, key.toNativeUtf8(allocator: _arena), _utf8);
    final value = _search(service, _servicePlane, name, nullptr, _throughParents);
    _releaseValue(name);
    if (value == nullptr) return null;
    final result = _typeOf(value) == type ? read(value) : null;
    _releaseValue(value);
    return result;
  }

  String? string(int service, String key) => _property(service, key, _stringType, (value) {
    const size = 1024;
    final buffer = _arena<Uint8>(size).cast<Utf8>();
    return _getString(value, buffer, size, _utf8) != 0 ? buffer.toDartString() : null;
  });

  int? integer(int service, String key) => _property(service, key, _numberType, (value) {
    final number = _arena<Int64>();
    return _getNumber(value, _int64, number) != 0 ? number.value : null;
  });

  String path(int service) {
    final buffer = _arena<Uint8>(512).cast<Utf8>(); // io_string_t
    return _path(service, _servicePlane, buffer) == 0 ? buffer.toDartString() : '';
  }
}
