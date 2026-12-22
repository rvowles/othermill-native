import 'dart:io';

import '../protocol/flow_controller.dart';
import 'linux_ports.dart';
import 'macos_ports.dart';
import 'windows_ports.dart';

/// The vendor's numbering of its mills.
enum TinyGType {
  /// The first Othermill: an AVR behind an FTDI FT230X.
  avrFtdi(1),

  /// Every later mill: two serial interfaces, control and data.
  armOpenMoko(2),

  /// Not a running mill: the bootloader of an ARM mill that waits for a
  /// firmware update. It must never be sent G-code or settings.
  armAtmel(3);

  final int number;
  const TinyGType(this.number);

  MachineArch get arch => this == avrFtdi ? MachineArch.avr : MachineArch.arm;
  String get label => this == avrFtdi ? 'AVR' : 'ARM';
  bool get runsMillFirmware => this != armAtmel;

  /// [description] is any text the system has about the chip.
  static TinyGType? fromUsb(int vendor, int product, String description) =>
      switch ((vendor, product)) {
        (0x1d50, 0x606d) => armOpenMoko,
        (0x03eb, 0x6124) => armAtmel,
        // FTDI chips are in many things
        (0x0403, _) when description.contains('FT230X') => avrFtdi,
        _ => null,
      };
}

/// A serial port on USB.
class DiscoveredPort {
  final String path;
  final int vendorId, productId;
  final int? interfaceNumber;
  final String serialNumber, productName;

  /// The same for all ports of one device, and different for every device.
  final String location;
  final String description;

  const DiscoveredPort({
    required this.path,
    required this.vendorId,
    required this.productId,
    this.interfaceNumber,
    this.serialNumber = '',
    this.productName = '',
    required this.location,
    this.description = '',
  });

  TinyGType? get type => TinyGType.fromUsb(vendorId, productId, description);

  @override
  String toString() =>
      '$path ${vendorId.toRadixString(16)}:${productId.toRadixString(16)} '
      'interface=$interfaceNumber serial=$serialNumber name=$productName location=$location';
}

class DiscoveredMachine {
  final TinyGType type;
  final String controlPort;
  final String? dataPort;
  final String serialNumber, productName, location;

  const DiscoveredMachine({
    required this.type,
    required this.controlPort,
    this.dataPort,
    this.serialNumber = '',
    this.productName = '',
    this.location = '',
  });

  String get deviceKey => '${type.number}:$serialNumber:$location';

  @override
  bool operator ==(Object other) =>
      other is DiscoveredMachine &&
      other.deviceKey == deviceKey &&
      other.controlPort == controlPort;
  @override
  int get hashCode => Object.hash(deviceKey, controlPort);
}

abstract final class MachineDiscovery {
  static List<DiscoveredPort> ports() => switch (Platform.operatingSystem) {
    'macos' => macosPorts(),
    'linux' => linuxPorts(),
    'windows' => windowsPorts(),
    _ => const [],
  };

  static List<DiscoveredMachine> machines() => machinesFrom(ports());

  /// An ARM mill is waiting for a firmware update. An Arduino Due in the same
  /// state looks identical.
  static bool millInUpdateMode() => ports().any((p) => p.type == TinyGType.armAtmel);

  static List<DiscoveredMachine> machinesFrom(Iterable<DiscoveredPort> ports) {
    final devices = <String, List<DiscoveredPort>>{};
    for (final port in ports) {
      if (port.type?.runsMillFirmware ?? false) {
        devices
            .putIfAbsent('${port.type!.number}-${port.location}-${port.serialNumber}', () => [])
            .add(port);
      }
    }
    final machines = <DiscoveredMachine>[];
    for (final found in devices.values) {
      found.sort((a, b) => (a.interfaceNumber ?? 999).compareTo(b.interfaceNumber ?? 999));
      final control = found.first;
      final type = control.type!;
      // Right after it is plugged in, only the data port may be there yet.
      if (type == TinyGType.armOpenMoko && (found.length < 2 || control.interfaceNumber != 0)) {
        continue;
      }
      machines.add(
        DiscoveredMachine(
          type: type,
          controlPort: control.path,
          dataPort: type == TinyGType.armOpenMoko ? found[1].path : null,
          serialNumber: control.serialNumber,
          productName: control.productName,
          location: control.location,
        ),
      );
    }
    return machines..sort((a, b) => a.controlPort.compareTo(b.controlPort));
  }
}
