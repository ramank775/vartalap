import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vartalap/main.dart' show networkSwitches;

void main() {
  test('only a move to another network counts as a switch', () async {
    const wifi = ConnectivityResult.wifi;
    const mobile = ConnectivityResult.mobile;
    const vpn = ConnectivityResult.vpn;
    const none = ConnectivityResult.none;
    Future<int> switches(List<List<ConnectivityResult>> reports) =>
        networkSwitches(Stream.fromIterable(reports)).length;

    expect(await switches([[wifi]]), 0, reason: 'where it already was');
    expect(await switches([[wifi], [mobile]]), 1);
    expect(await switches([[wifi], [none], [wifi]]), 1, reason: 'back');
    expect(await switches([[none], [mobile]]), 1, reason: 'started offline');
    expect(await switches([[wifi], [none]]), 0, reason: 'nowhere to go');
    expect(await switches([[wifi], [wifi, vpn], [vpn], [wifi]]), 0);
  });
}
