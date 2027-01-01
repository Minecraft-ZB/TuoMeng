import 'package:flutter_test/flutter_test.dart';
import 'package:tuomeng/core/call_reconnect_coordinator.dart';
import 'package:tuomeng/core/device_audio_coordinator.dart';

void main(){
 testWidgets('接管重连统一撤销旧定时器，退房不再重连', (tester) async {
   final c=CallReconnectCoordinator();
   final calls=<String>[];
   c.poll(true,()=>calls.add('poll'));
   c.renewAfter(const Duration(seconds:2),()=>calls.add('renew'));
   c.watchSdk(()=>calls.add('sdk'));
   c.recheck(()=>calls.add('probe'));
   expect(c.hasTimers,isTrue);
   c.begin(()=>calls.add('deadline'));
   c.retry(CallReconnectCoordinator.backoff(1),()=>calls.add('retry'));
   await tester.pump(const Duration(seconds:61));
   expect(calls,['retry']);
   c.retry(CallReconnectCoordinator.backoff(5),()=>calls.add('late'));
   c.reset();
   expect(c.hasTimers,isFalse);
   await tester.pump(const Duration(minutes:6));
   expect(calls,['retry']);
 });
 testWidgets('事件在线一分钟只对账一次，离线改为定期复查', (tester) async {
   var count=0;
   final c=CallReconnectCoordinator();
   c.poll(true,()=>count++);
   await tester.pump(const Duration(minutes:1));
   expect(count,1);
   c.poll(false,()=>count++);
   await tester.pump(const Duration(seconds:8));
   expect(count,2);
   c.reset();
 });
 test('原生设备切换失败不能锁死后来排队的切换',() async{
   final devices=DeviceAudioCoordinator();
   final first=devices.enqueue(()async{throw StateError('offline');});
   final second=devices.enqueue(()async{devices.output='recovered';});
   await expectLater(first,throwsStateError);
   await second;
   expect(devices.output,'recovered');
 });
}
