import { describe, expect, it } from '@ohos/hypium';
import { ConversationPreview } from '../main/ets/model/ConversationPreview';

export default function conversationPreviewTest(): void {
  describe('ConversationPreview', () => {
    it('translatesOnlyOtherSpeakersAndFinishes', 0, () => {
      const sample = new ConversationPreview();
      expect(sample.records[0].isTranslating).assertEqual(true);
      sample.advance();
      expect(sample.records[0].translatedText).assertEqual('请问哪趟列车去机场？');
      sample.advance();
      expect(sample.records[1].role).assertEqual('SELF');
      expect(sample.records[1].translatedText === null).assertEqual(true);
      for (let i = 0; i < 20; i++) sample.advance();
      expect(sample.finished).assertEqual(true);
      expect(sample.records.length).assertEqual(6);
      expect(sample.records[5].isTranslating).assertEqual(false);
    });

    it('preservesPauseAndPendingTranslationThroughUndo', 0, () => {
      const sample = new ConversationPreview();
      sample.paused = true;
      sample.advance();
      sample.clear();
      sample.advance();
      expect(sample.records.length).assertEqual(0);
      sample.undo();
      sample.advance();
      expect(sample.records[0].isTranslating).assertEqual(true);
      sample.paused = false;
      sample.advance();
      expect(sample.records[0].isTranslating).assertEqual(false);
    });

    it('expiresUndoAndIsolatesRuns', 0, () => {
      const first = new ConversationPreview();
      const second = new ConversationPreview();
      first.advance();
      expect(second.records[0].isTranslating).assertEqual(true);
      first.clear();
      first.discardUndo();
      first.undo();
      first.advance();
      expect(first.records.length).assertEqual(0);
      expect(second.records.length).assertEqual(1);
    });
  });
}
