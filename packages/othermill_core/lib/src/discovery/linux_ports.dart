import 'dart:io';

import 'machine_discovery.dart';

/// Finds USB serial ports in sysfs.
List<DiscoveredPort> linuxPorts({String sys = '/sys', String dev = '/dev'}) {
  final class_ = Directory('$sys/class/tty');
  if (!class_.existsSync()) return const [];
  return [for (final tty in class_.listSync()) ?_port(tty.path, dev)];
}

DiscoveredPort? _port(String tty, String dev) {
  Directory directory;
  try {
    directory = Directory(Directory('$tty/device').resolveSymbolicLinksSync());
  } on FileSystemException {
    return null; // not a real device
  }
  String? read(String name) {
    final file = File('${directory.path}/$name');
    try {
      return file.existsSync() ? file.readAsStringSync().trim() : null;
    } on FileSystemException {
      return null;
    }
  }

  // Up from the port through its USB interface to the USB device
  String? interface;
  while (directory.path != directory.parent.path) {
    interface ??= read('bInterfaceNumber');
    final vendor = read('idVendor');
    if (vendor != null) {
      final product = read('product') ?? '';
      return DiscoveredPort(
        path: '$dev/${tty.split('/').last}',
        vendorId: int.tryParse(vendor, radix: 16) ?? 0,
        productId: int.tryParse(read('idProduct') ?? '', radix: 16) ?? 0,
        interfaceNumber: int.tryParse(interface ?? '', radix: 16),
        serialNumber: read('serial') ?? '',
        productName: product,
        location: directory.path.split('/').last,
        description: product,
      );
    }
    directory = directory.parent;
  }
  return null;
}
