import { describe, expect, it } from '@ohos/hypium';
import { PauseConfirmation } from '../main/ets/model/PauseConfirmation';
import { ConversationPreview } from '../main/ets/model/ConversationPreview';

export default function conversationPreviewTest(): void {
  describe('ConversationPreview', () => {
    it('rejectsDuplicateOrExpiredConfirmation', 0, () => {
      const gate = new PauseConfirmation();
      gate.begin();
      expect(gate.accept()).assertFalse();
      expect(gate.pending).assertTrue();
      expect(gate.accept(Date.now() + 500)).assertTrue();
      expect(gate.accept(Date.now() + 600)).assertFalse();
      gate.begin();
      expect(gate.accept(Date.now() + 3000)).assertFalse();
      expect(gate.pending).assertFalse();
    });

    it('cancelAndReaderModeKeepControlExplicit', 0, () => {
      const gate = new PauseConfirmation();
      gate.begin();
      expect(gate.cancel()).assertTrue();
      expect(gate.accept(Date.now() + 500)).assertFalse();
      gate.begin(true);
      expect(gate.accept(Date.now() + 10000)).assertTrue();
    });

    it('extendedPreviewHasUniqueIdsForThirtyMinutes', 0, () => {
      const sample = new ConversationPreview(true);
      for (let i: number = 0; i < 1800; ++i) sample.tick();
      expect(sample.finished).assertFalse();
      const records = sample.records;
      expect(records.length).assertEqual(433);
      for (let i: number = 1; i < records.length; ++i) {
        expect(records[i].id < records[i - 1].id).assertTrue();
        expect(records[i].timestampMs > records[i - 1].timestampMs).assertTrue();
      }
    });

    it('previewPausesWithoutChangingItsTimeline', 0, () => {
      const sample = new ConversationPreview();
      expect(sample.records.length).assertEqual(1);
      sample.paused = true;
      sample.tick();
      expect(sample.elapsed).assertEqual(0);
      sample.paused = false;
      for (let i: number = 0; i < 4; i++) sample.tick();
      expect(sample.records.length).assertEqual(2);
      expect(sample.records[1].role).assertEqual('SELF');
    });

    it('undoRestoresClearedLinesAndKeepsLaterOnes', 0, () => {
      const sample = new ConversationPreview();
      sample.clear();
      expect(sample.records.length).assertEqual(0);
      for (let i: number = 0; i < 4; i++) sample.tick();
      expect(sample.records.length).assertEqual(1);
      sample.undo();
      expect(sample.records.length).assertEqual(2);
      expect(sample.records[0].timestampMs).assertEqual(0);
    });

    it('previewFinishesOnceAndHasNoSharedSessionState', 0, () => {
      const sample = new ConversationPreview();
      for (let i: number = 0; i < 30; i++) sample.tick();
      expect(sample.elapsed).assertEqual(25);
      expect(sample.finished).assertTrue();
      expect(sample.records.length).assertEqual(6);
      const fresh = new ConversationPreview();
      expect(fresh.records.length).assertEqual(1);
      expect(fresh.finished).assertFalse();
    });
  });
}
