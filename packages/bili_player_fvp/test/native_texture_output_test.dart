import 'package:bili_player/bili_player.dart';
import 'package:bili_player_fvp/src/native_texture_video_output.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('resume reveals a texture whose first frame was missed', (
    tester,
  ) async {
    final output = NativeTextureVideoOutput();
    addTearDown(output.dispose);
    final owner = Object();
    output.attach(owner);
    output.bind(1, const VideoDimensions(1280, 720));
    // Opening while iOS is inactive can schedule the reveal frame for a frame
    // that is never painted.
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump();
    expect(output.frameReady.value, isFalse);

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(output.frameReady.value, isTrue);
  });
}
