import conversationPreviewTest from './ConversationPreview.test';
import coreLogicTest from './CoreLogic.test';

export default function testsuite(): void {
  coreLogicTest();
  conversationPreviewTest();
}
