import { hilog } from '@kit.PerformanceAnalysisKit';
import { OfflineModelManager } from '../../../download/OfflineModelManager';
import {
  findSpeechSpeedConfig,
  LanguageOption,
  SpeechSpeedConfig,
  ThermalTier,
  TtsVoiceOption,
} from '../../../model/InterpreterModels';
import { AudioRouteController } from '../../../system/AudioRouteController';
import { RunStamp, TranslationChunk } from '../../contracts/PipelineTypes';
import { ClauseSplitter } from './ClauseSplitter';
import { TtsEngine, TtsSynthesisBackend } from './TtsEngine';

const DOMAIN: number = 0x3210;
const TAG: string = 'TtsLayer';
const BACKPRESSURE_DROP_MS: number = 25000;

interface SourceTurnPlayback {
  modelDeferred: boolean;
}

interface UtteranceStreamState {
  dispatchedLen: number;
  source: SourceTurnPlayback;
}

interface PlaybackQueueItem {
  stamp: RunStamp;
  ttsEpoch: number;
  canSpeak: () => boolean;
  source: SourceTurnPlayback;
  itemId: number;
  text: string;
  lang: LanguageOption;
  enqueuedAtMs: number;
}

/**
 * ⑤ TTS 语音合成与播报层（ClauseSplitter + CoreSpeechKit NPU / Supertonic 3 + AudioRouteController）：
 * 消费 TranslationChunk 流，独立判定何时断句开口、管理播报队列和背压丢弃，不感知翻译模型实现。
 */
export class TtsLayer {
  private readonly engine: TtsSynthesisBackend;
  private readonly routeCtrl: AudioRouteController | null;

  private playbackQueue: PlaybackQueueItem[] = [];
  private streamStates: Map<number, UtteranceStreamState> = new Map<number, UtteranceStreamState>();
  private playingAudio: boolean = false;
  private drainIdlePromise: Promise<void> | null = null;
  private playbackSerial: number = 0;
  private manualPlayback: number = 0;
  private speechSpeed: SpeechSpeedConfig = findSpeechSpeedConfig('NORMAL');
  private muted: boolean = false;
  private thermalTier: ThermalTier = 'NORMAL';
  private onPlayingSubtitleChanged?: (itemId: number | null) => void;

  constructor(routeCtrl: AudioRouteController | null, engine?: TtsSynthesisBackend) {
    this.routeCtrl = routeCtrl;
    this.engine = engine !== undefined ? engine : new TtsEngine();
  }

  setOnPlaybackModelPending(listener: () => void): void {
    this.engine.setOnPlaybackModelPending(listener);
  }

  setOnPlayingSubtitleChanged(listener: (itemId: number | null) => void): void {
    this.onPlayingSubtitleChanged = listener;
  }

  setVoices(zhPerson: number, foreignSid: number): void {
    this.engine.setVoices(zhPerson, foreignSid);
  }

  setSpeechSpeed(speed: SpeechSpeedConfig): void {
    this.speechSpeed = speed;
  }

  setMuted(muted: boolean): void {
    this.muted = muted;
    if (muted) {
      this.cancelPlayback();
    }
  }

  setThermalTier(tier: ThermalTier): void {
    this.thermalTier = tier;
    if (tier === 'HOT') {
      this.cancelPlayback();
    }
  }

  getBackendLabel(): string {
    return this.engine.getBackendLabel();
  }

  isReady(): boolean {
    return this.engine.isReady();
  }

  isSupertonicLoaded(): boolean {
    return this.engine.isSupertonicLoaded();
  }

  isReadyForLang(langCode: string): boolean {
    return this.engine.isReadyForLang(langCode);
  }

  async initialize(modelManager: OfflineModelManager): Promise<void> {
    await this.engine.initialize(modelManager);
  }

  async previewVoice(voice: TtsVoiceOption, speedRate: number): Promise<boolean> {
    return this.engine.previewVoice(voice, speedRate, this.routeCtrl);
  }

  cancelPlayback(): void {
    this.playbackSerial++;
    this.manualPlayback = 0;
    this.playbackQueue = [];
    this.streamStates.clear();
    if (this.routeCtrl !== null) {
      this.routeCtrl.abortPlayback();
    }
    if (this.onPlayingSubtitleChanged !== undefined) {
      this.onPlayingSubtitleChanged(null);
    }
  }

  async waitIdle(): Promise<void> {
    if (this.drainIdlePromise !== null) {
      await this.drainIdlePromise;
    }
  }

  onTranslationChunk(
    chunk: TranslationChunk,
    lang: LanguageOption,
    stamp: RunStamp,
    canSpeakForStamp: (s: RunStamp) => boolean
  ): void {
    if (this.muted || this.thermalTier === 'HOT' || !lang.supportsTts || !canSpeakForStamp(stamp)) {
      if (chunk.final) {
        this.streamStates.delete(chunk.utteranceId);
      }
      return;
    }

    let state: UtteranceStreamState | undefined = this.streamStates.get(chunk.utteranceId);
    if (state === undefined) {
      state = {
        dispatchedLen: 0,
        source: { modelDeferred: false },
      };
      this.streamStates.set(chunk.utteranceId, state);
    }

    const epoch: number = this.playbackSerial;
    const canSpeak = (): boolean =>
      epoch === this.playbackSerial && !this.muted && this.thermalTier !== 'HOT' && canSpeakForStamp(stamp);

    if (!chunk.final) {
      while (true) {
        const readyEnd: number = ClauseSplitter.findReadyClauseEnd(chunk.text, state.dispatchedLen, lang.code);
        if (readyEnd <= state.dispatchedLen) {
          break;
        }
        const clause: string = chunk.text.slice(state.dispatchedLen, readyEnd).trim();
        state.dispatchedLen = readyEnd;
        if (clause.length > 0) {
          this.enqueuePlayback({
            stamp: stamp,
            ttsEpoch: epoch,
            canSpeak: canSpeak,
            source: state.source,
            itemId: chunk.recordId,
            text: clause,
            lang: lang,
            enqueuedAtMs: Date.now(),
          });
        }
      }
      return;
    }

    const remaining: string = state.dispatchedLen < chunk.text.length
      ? chunk.text.slice(state.dispatchedLen).trim()
      : (state.dispatchedLen === 0 ? chunk.text.trim() : '');
    this.streamStates.delete(chunk.utteranceId);
    if (remaining.length > 0) {
      this.enqueuePlayback({
        stamp: stamp,
        ttsEpoch: epoch,
        canSpeak: canSpeak,
        source: state.source,
        itemId: chunk.recordId,
        text: remaining,
        lang: lang,
        enqueuedAtMs: Date.now(),
      });
    }
  }

  private enqueuePlayback(task: PlaybackQueueItem): void {
    if (task.source.modelDeferred || !task.lang.supportsTts || !task.canSpeak()) {
      return;
    }
    this.playbackQueue.push(task);
    this.kickPlayback();
  }

  private kickPlayback(): void {
    if (!this.playingAudio && this.manualPlayback === 0 && this.playbackQueue.length > 0) {
      const work: Promise<void> = this.drainPlaybackQueue();
      this.drainIdlePromise = work.then((): void => {}, (): void => {});
    }
  }

  private async drainPlaybackQueue(): Promise<void> {
    this.playingAudio = true;
    let activeItemId: number = -1;
    try {
      while (this.manualPlayback === 0 && this.playbackQueue.length > 0) {
        const task: PlaybackQueueItem = this.playbackQueue.shift()!;
        if (task.source.modelDeferred || !task.canSpeak()) {
          continue;
        }
        if (
          this.playbackQueue.length > 0 &&
          task.itemId !== activeItemId &&
          (Date.now() - task.enqueuedAtMs > BACKPRESSURE_DROP_MS)
        ) {
          continue;
        }
        activeItemId = task.itemId;
        let announcedPlaying: boolean = false;
        const clauses: string[] = ClauseSplitter.splitForStreaming(task.text);
        try {
          for (let idx = 0; idx < clauses.length; idx++) {
            if (!task.canSpeak() || task.source.modelDeferred) {
              break;
            }
            if (!this.engine.isReadyForLang(task.lang.code)) {
              task.source.modelDeferred = true;
            } else if (!announcedPlaying) {
              announcedPlaying = true;
              if (this.onPlayingSubtitleChanged !== undefined) {
                this.onPlayingSubtitleChanged(task.itemId);
              }
            }
            const played: boolean = await this.engine.streamSynthesizeAndPlay(
              clauses[idx],
              task.lang,
              this.speechSpeed.rate,
              this.routeCtrl
            );
            if (!played) {
              break;
            }
          }
        } finally {
          if (announcedPlaying && task.canSpeak() && this.manualPlayback === 0) {
            if (this.onPlayingSubtitleChanged !== undefined) {
              this.onPlayingSubtitleChanged(null);
            }
          }
        }
      }
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'Playback failed: %{public}s', JSON.stringify(err));
    } finally {
      this.playingAudio = false;
      this.kickPlayback();
    }
  }

  async replayText(
    text: string,
    targetLang: LanguageOption,
    itemId: number | null = null,
    canStartManual: () => boolean = (): boolean => true
  ): Promise<boolean> {
    if (text.trim().length === 0 || !targetLang.supportsTts || this.thermalTier === 'HOT' || !canStartManual()) {
      return false;
    }
    this.cancelPlayback();
    const ticket: number = this.playbackSerial;
    this.manualPlayback = ticket;
    if (itemId !== null && this.onPlayingSubtitleChanged !== undefined) {
      this.onPlayingSubtitleChanged(itemId);
    }
    try {
      const clauses: string[] = ClauseSplitter.splitForStreaming(text);
      for (let i = 0; i < clauses.length; i++) {
        if (this.manualPlayback !== ticket) {
          return false;
        }
        const played: boolean = await this.engine.streamSynthesizeAndPlay(
          clauses[i],
          targetLang,
          this.speechSpeed.rate,
          this.routeCtrl,
          undefined,
          true
        );
        if (!played) {
          return false;
        }
      }
      return this.manualPlayback === ticket;
    } finally {
      if (this.manualPlayback === ticket) {
        this.manualPlayback = 0;
        if (this.onPlayingSubtitleChanged !== undefined) {
          this.onPlayingSubtitleChanged(null);
        }
        this.kickPlayback();
      }
    }
  }

  release(): void {
    this.cancelPlayback();
    this.engine.release();
  }
}
