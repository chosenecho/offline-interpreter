import sessionLifecycleTest from './SessionLifecycle.test';
import sessionControlTest from './SessionControl.test';
import subtitleReplayTest from './SubtitleReplay.test';
import conversationPreviewTest from './ConversationPreview.test';
import coreLogicTest from './CoreLogic.test';

export default function testsuite(): void {
  coreLogicTest();
  sessionControlTest();
  sessionLifecycleTest();
  conversationPreviewTest();
  subtitleReplayTest();
}
