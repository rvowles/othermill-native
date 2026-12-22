@TestOn('vm')
library;

import 'dart:io';

import 'package:othermill_core/othermill_core.dart';
import 'package:othermill_core/src/discovery/linux_ports.dart';
import 'package:othermill_core/src/discovery/windows_ports.dart';
import 'package:test/test.dart';

DiscoveredPort armPort(
  String path,
  int? interface, {
  String location = '1',
  String serial = 'LING',
}) => DiscoveredPort(
  path: path,
  vendorId: 0x1d50,
  productId: 0x606d,
  interfaceNumber: interface,
  serialNumber: serial,
  location: location,
);

class FakeRegistry implements RegistryReader {
  final Map<String, Map<String, String>> keys;
  FakeRegistry(this.keys);

  @override
  List<String> subkeys(String path) => {
    for (final key in keys.keys)
      if (key.startsWith('$path\\')) key.substring(path.length + 1).split('\\').first,
  }.toList();

  @override
  Map<String, String> strings(String path) => keys[path] ?? const {};
}

void main() {
  test('USB IDs', () {
    expect(TinyGType.fromUsb(0x1d50, 0x606d, ''), TinyGType.armOpenMoko);
    expect(TinyGType.fromUsb(0x0403, 0x6015, 'IOService:/x/FT230X/y'), TinyGType.avrFtdi);
    expect(TinyGType.fromUsb(0x0403, 0x6015, 'Always Wonder'), isNull);
    expect(TinyGType.fromUsb(0x03eb, 0x6124, ''), TinyGType.armAtmel);
    expect(TinyGType.fromUsb(0x2341, 0x0043, ''), isNull);
    expect(TinyGType.armAtmel.runsMillFirmware, isFalse);
  });

  test('ports are grouped into mills', () {
    final mills = MachineDiscovery.machinesFrom([
      armPort('B1', 2), armPort('B0', 0), //
      armPort('A0', 0, location: '2', serial: 'ORM'),
      armPort('A1', 2, location: '2', serial: 'ORM'),
      const DiscoveredPort(path: 'U', vendorId: 0x3eb, productId: 0x6124, location: '3'),
    ]);
    expect(mills.map((m) => (m.controlPort, m.dataPort)), [('A0', 'A1'), ('B0', 'B1')]);
  });

  test('an ARM mill is only offered with its control port', () {
    expect(MachineDiscovery.machinesFrom([armPort('B1', 2)]), isEmpty);
    expect(MachineDiscovery.machinesFrom([armPort('B0', 0)]), isEmpty);
    expect(MachineDiscovery.machinesFrom([armPort('B1', 2), armPort('B2', 4)]), isEmpty);
  });

  test('Linux: ports are found in sysfs', () {
    final root = Directory.systemTemp.createTempSync('othermill');
    addTearDown(() => root.deleteSync(recursive: true));
    void file(String path, String text) => File('${root.path}/$path')
      ..createSync(recursive: true)
      ..writeAsStringSync('$text\n');
    void tty(String name, String device) {
      Directory('${root.path}/devices/$device').createSync(recursive: true);
      Directory('${root.path}/class/tty/$name').createSync(recursive: true);
      Link('${root.path}/class/tty/$name/device').createSync('${root.path}/devices/$device');
    }

    for (final (device, vendor, product, name) in [
      ('usb1/1-2', '1d50', '606d', 'Othermill Pro'),
      ('usb1/1-3', '0403', '6015', 'FT230X Basic UART'),
    ]) {
      file('devices/$device/idVendor', vendor);
      file('devices/$device/idProduct', product);
      file('devices/$device/product', name);
      file('devices/$device/serial', 'TOFU');
    }
    file('devices/usb1/1-2/1-2:1.0/bInterfaceNumber', '00');
    file('devices/usb1/1-2/1-2:1.2/bInterfaceNumber', '02');
    file('devices/usb1/1-3/1-3:1.0/bInterfaceNumber', '00');
    tty('ttyACM0', 'usb1/1-2/1-2:1.0');
    tty('ttyACM1', 'usb1/1-2/1-2:1.2');
    tty('ttyUSB0', 'usb1/1-3/1-3:1.0/ttyUSB0'); // one level deeper, as usb-serial does
    Directory('${root.path}/class/tty/tty0').createSync(); // no device

    final mills = MachineDiscovery.machinesFrom(linuxPorts(sys: root.path));
    expect(mills.map((m) => (m.type, m.controlPort, m.dataPort, m.serialNumber)), [
      (TinyGType.armOpenMoko, '/dev/ttyACM0', '/dev/ttyACM1', 'TOFU'),
      (TinyGType.avrFtdi, '/dev/ttyUSB0', null, 'TOFU'),
    ]);
  }, testOn: '!windows');

  test('Windows: ports are found in the registry', () {
    const e = r'SYSTEM\CurrentControlSet\Enum';
    final registry = FakeRegistry({
      r'HARDWARE\DEVICEMAP\SERIALCOMM': {
        r'\Device\USBSER000': 'COM3',
        'b': 'COM12',
        'c': 'COM7',
        'd': 'COM8',
      },
      '$e\\USB\\VID_1D50&PID_606D\\LINGLING': {'ParentIdPrefix': '7&1a2b&0'},
      '$e\\USB\\VID_1D50&PID_606D\\ORMKORN': {'ParentIdPrefix': '7&9f9f&0'},
      '$e\\USB\\VID_1D50&PID_606D&MI_00\\7&1a2b&0&0000\\Device Parameters': {'PortName': 'COM12'},
      '$e\\USB\\VID_1D50&PID_606D&MI_02\\7&1a2b&0&0002\\Device Parameters': {'PortName': 'COM3'},
      // was plugged in once
      '$e\\USB\\VID_1D50&PID_606D&MI_00\\7&9f9f&0&0000\\Device Parameters': {'PortName': 'COM5'},
      '$e\\USB\\VID_1D50&PID_606D&MI_02\\7&9f9f&0&0002\\Device Parameters': {'PortName': 'COM6'},
      '$e\\FTDIBUS\\VID_0403+PID_6015+DB00CHAGA\\0000\\Device Parameters': {'PortName': 'COM7'},
      '$e\\FTDIBUS\\VID_0403+PID_6001+A5XYZA\\0000\\Device Parameters': {'PortName': 'COM8'},
    });
    final mills = MachineDiscovery.machinesFrom(windowsPorts(registry));
    expect(mills.map((m) => (m.type, m.controlPort, m.dataPort, m.serialNumber)), [
      (TinyGType.armOpenMoko, 'COM12', 'COM3', 'LINGLING'),
      (TinyGType.avrFtdi, 'COM7', null, 'DB00CHAG'),
    ]);
  });

  test('looking for ports works on this computer', () {
    expect(MachineDiscovery.ports, returnsNormally);
    expect(MachineDiscovery.machines, returnsNormally);
  });
}
