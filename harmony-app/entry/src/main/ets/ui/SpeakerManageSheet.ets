import {
  getSpeakerDisplayName,
  SessionSpeakerItem,
  SPEAKER_PALETTE,
  SpeakerColorSwatch,
} from '../model/InterpreterModels';
import { interpreterStore } from '../viewmodel/InterpreterState';

/**
 * 编辑说话人半窗（SpeakerManageSheet）：
 * - 标题由原生 bindSheet title 承载；
 * - 支持改名锁定，以及把同一个人被拆开的发言一键合并。
 */
@ComponentV2
export struct SpeakerManageSheet {
  @Param speakerId: string = '';
  @Param onClose: () => void = (): void => {};

  @Local nameInput: string = '';

  private readonly storeRef = interpreterStore;

  aboutToAppear(): void {
    this.syncInputFromProfile();
  }

  @Monitor('speakerId')
  onSpeakerIdChanged(): void {
    this.syncInputFromProfile();
  }

  private findProfile(id: string): SessionSpeakerItem | null {
    const list: SessionSpeakerItem[] = this.storeRef.speakerProfiles;
    for (let i = 0; i < list.length; i++) {
      if (list[i].id === id) {
        return list[i];
      }
    }
    return null;
  }

  private syncInputFromProfile(): void {
    const prof: SessionSpeakerItem | null = this.findProfile(this.speakerId);
    this.nameInput = prof !== null ? getSpeakerDisplayName(prof) : `说话人 ${this.speakerId}`;
  }

  private swatchFor(prof: SessionSpeakerItem | null): SpeakerColorSwatch {
    const idx: number = prof !== null ? (prof.colorIndex % SPEAKER_PALETTE.length) : 0;
    return SPEAKER_PALETTE[idx];
  }

  private otherSpeakers(): SessionSpeakerItem[] {
    return this.storeRef.speakerProfiles.filter(
      (item: SessionSpeakerItem): boolean => item.id !== this.speakerId
    );
  }

  private handleSaveRename(): void {
    const trimmed: string = this.nameInput.trim();
    if (trimmed.length === 0 || this.speakerId.length === 0) {
      return;
    }
    this.storeRef.renameSpeaker(this.speakerId, trimmed);
    this.storeRef.triggerHaptic(12);
    this.storeRef.showTransientNotice(`已改名为「${trimmed}」`, 'ok', 1600);
    this.onClose();
  }

  private handleMergeInto(target: SessionSpeakerItem): void {
    if (this.speakerId.length === 0 || target.id === this.speakerId) {
      return;
    }
    const targetName: string = getSpeakerDisplayName(target);
    this.storeRef.mergeSpeakers(this.speakerId, target.id);
    this.storeRef.triggerHaptic(18);
    this.storeRef.showTransientNotice(`已合并为「${targetName}」`, 'ok', 1800);
    this.onClose();
  }

  build() {
    Column({ space: 18 }) {
      // 当前角色概览
      Row({ space: 10 }) {
        Column()
          .width(12)
          .height(12)
          .borderRadius(6)
          .backgroundColor(this.swatchFor(this.findProfile(this.speakerId)).accentHex)

        Text(this.findProfile(this.speakerId) !== null
          ? getSpeakerDisplayName(this.findProfile(this.speakerId)!)
          : `说话人 ${this.speakerId}`)
          .fontSize(16)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('sys.color.font_primary'))

        Blank()

        Text(`共 ${this.findProfile(this.speakerId)?.sampleCount ?? 0} 条发言`)
          .fontSize(12)
          .fontColor($r('sys.color.font_secondary'))
      }
      .width('100%')

      // 修改名称
      Column({ space: 8 }) {
        Text('修改名称')
          .fontSize(13)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('sys.color.font_secondary'))
          .width('100%')

        Row({ space: 10 }) {
          TextInput({ text: this.nameInput, placeholder: '输入对方名字，例如 Alex、王总' })
            .layoutWeight(1)
            .height(42)
            .borderRadius(14)
            .backgroundColor($r('app.color.surface_elevated'))
            .fontSize(15)
            .fontColor($r('sys.color.font_primary'))
            .onChange((val: string) => {
              this.nameInput = val;
            })
            .onSubmit(() => {
              this.handleSaveRename();
            })

          Button('保存')
            .height(42)
            .padding({ left: 18, right: 18 })
            .type(ButtonType.Capsule)
            .fontSize(14)
            .fontWeight(FontWeight.Medium)
            .fontColor(Color.White)
            .backgroundColor($r('app.color.fluid_blue'))
            .enabled(this.nameInput.trim().length > 0)
            .onClick(() => {
              this.handleSaveRename();
            })
        }
        .width('100%')
      }
      .width('100%')

      // 合并为同一人
      if (this.otherSpeakers().length > 0) {
        Column({ space: 10 }) {
          Text('其实是同一个人？点击合并')
            .fontSize(13)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('sys.color.font_secondary'))
            .width('100%')

          Flex({ wrap: FlexWrap.Wrap }) {
            ForEach(
              this.otherSpeakers(),
              (other: SessionSpeakerItem) => {
                Button() {
                  Row({ space: 6 }) {
                    Column()
                      .width(8)
                      .height(8)
                      .borderRadius(4)
                      .backgroundColor(this.swatchFor(other).accentHex)
                    Text(`合并到 ${getSpeakerDisplayName(other)}`)
                      .fontSize(13)
                      .fontWeight(FontWeight.Medium)
                      .fontColor($r('sys.color.font_primary'))
                  }
                  .padding({ left: 12, right: 14 })
                }
                .height(36)
                .type(ButtonType.Capsule)
                .backgroundColor($r('app.color.surface_elevated'))
                .border({ width: 0.6, color: $r('app.color.hairline_divider') })
                .margin({ right: 8, bottom: 8 })
                .onClick(() => {
                  this.handleMergeInto(other);
                })
              },
              (other: SessionSpeakerItem): string => other.id
            )
          }
          .width('100%')
        }
        .width('100%')
      }
    }
    .width('100%')
    .padding({ left: 20, right: 20, top: 4, bottom: 28 })
  }
}
