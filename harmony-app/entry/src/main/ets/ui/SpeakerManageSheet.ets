import { speakerTint } from './theme/UiTokens';
import { getSpeakerDisplayName, SessionSpeakerItem } from '../model/InterpreterModels';
import { interpreterStore } from '../viewmodel/InterpreterState';

@ComponentV2
export struct SpeakerManageSheet {
  @Param speakerId: string = '';
  @Param onClose: () => void = (): void => {};
  @Local nameInput: string = '';
  private readonly storeRef = interpreterStore;

  aboutToAppear(): void { this.syncInputFromProfile(); }
  @Monitor('speakerId') onSpeakerIdChanged(): void { this.syncInputFromProfile(); }

  private findProfile(id: string): SessionSpeakerItem | null {
    return this.storeRef.speakerProfiles.find((p: SessionSpeakerItem): boolean => p.id === id) ?? null;
  }

  private syncInputFromProfile(): void {
    const prof: SessionSpeakerItem | null = this.findProfile(this.speakerId);
    this.nameInput = prof !== null ? getSpeakerDisplayName(prof) : `说话人 ${this.speakerId}`;
  }

  private otherSpeakers(): SessionSpeakerItem[] {
    return this.storeRef.speakerProfiles.filter((item: SessionSpeakerItem): boolean => item.id !== this.speakerId);
  }

  private handleSaveRename(): void {
    const trimmed: string = this.nameInput.trim();
    if (trimmed.length === 0 || this.speakerId.length === 0) return;
    if (!this.storeRef.renameSpeaker(this.speakerId, trimmed)) {
      this.storeRef.showTransientNotice('未能保存名称，请重试', 'warn');
      return;
    }
    this.storeRef.triggerHaptic(12);
    this.storeRef.showTransientNotice(`已改名为「${trimmed}」`, 'ok', 1600);
    this.onClose();
  }

  private handleMergeInto(target: SessionSpeakerItem): void {
    if (this.speakerId.length === 0 || target.id === this.speakerId) return;
    const targetName: string = getSpeakerDisplayName(target);
    const owner: string = this.storeRef.currentSessionId;
    const from: string = this.speakerId;
    this.getUIContext().showAlertDialog({
      title: '合并说话人？', message: '此人的所有发言将归入「' + targetName + '」，合并后无法拆分。',
      primaryButton: { value: '取消', action: (): void => {} },
      secondaryButton: { value: '确认合并', action: (): void => {
        if (owner !== this.storeRef.currentSessionId || !this.storeRef.mergeSpeakers(from, target.id)) {
          this.storeRef.showTransientNotice('合并失败，请重新选择说话人', 'warn');
          return;
        }
        this.storeRef.triggerHaptic(18);
        this.storeRef.showTransientNotice('已合并到「' + targetName + '」', 'ok', 1800);
        this.onClose();
      } },
    });
  }

  build() {
    Scroll() {
      Column({ space: 18 }) {
        Row({ space: 10 }) {
          Column().width(12).height(12).borderRadius(6).backgroundColor(speakerTint(this.findProfile(this.speakerId)?.colorIndex ?? 0))
          Text(this.findProfile(this.speakerId) !== null ? getSpeakerDisplayName(this.findProfile(this.speakerId)!) : `说话人 ${this.speakerId}`)
            .fontSize(16).fontWeight(FontWeight.Medium).fontColor($r('sys.color.font_primary'))
            .layoutWeight(1).maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
          Text(`共 ${this.findProfile(this.speakerId)?.sampleCount ?? 0} 条发言`).fontSize(12).fontColor($r('sys.color.font_secondary'))
        }.width('100%')

        Column({ space: 8 }) {
          Text('修改名称').fontSize(13).fontWeight(FontWeight.Medium).fontColor($r('sys.color.font_secondary')).width('100%')
          Row({ space: 10 }) {
            TextInput({ text: this.nameInput, placeholder: '输入对方名字，例如 Alex、王总' })
              .layoutWeight(1).constraintSize({ minHeight: 44 }).borderRadius(14).backgroundColor($r('app.color.surface_elevated'))
              .fontSize(15).fontColor($r('sys.color.font_primary'))
              .onChange((val: string): void => { this.nameInput = val; }).onSubmit((): void => { this.handleSaveRename(); })
            Button('保存').constraintSize({ minHeight: 44 }).padding({ left: 18, right: 18 }).type(ButtonType.Capsule).fontSize(14)
              .fontWeight(FontWeight.Medium).fontColor($r('app.color.canvas_bg')).backgroundColor($r('app.color.action_fill'))
              .enabled(this.nameInput.trim().length > 0).onClick((): void => { this.handleSaveRename(); })
          }.width('100%')
        }.width('100%')

        if (this.otherSpeakers().length > 0) {
          Column({ space: 10 }) {
            Text('合并同一人的发言').fontSize(13).fontWeight(FontWeight.Medium).fontColor($r('sys.color.font_secondary')).width('100%')
            Flex({ wrap: FlexWrap.Wrap }) {
              ForEach(this.otherSpeakers(), (other: SessionSpeakerItem) => {
                Button() {
                  Row({ space: 6 }) {
                    Column().width(8).height(8).borderRadius(4).backgroundColor(speakerTint(other.colorIndex))
                    Text(`合并到 ${getSpeakerDisplayName(other)}`).flexShrink(1).fontSize(13).fontWeight(FontWeight.Medium).fontColor($r('sys.color.font_primary'))
                  }.padding({ left: 12, right: 14 })
                }.constraintSize({ minHeight: 44, maxWidth: '96%' }).type(ButtonType.Capsule).backgroundColor($r('app.color.surface_elevated'))
                  .border({ width: 0.6, color: $r('app.color.hairline_divider') }).margin({ right: 8, bottom: 8 })
                  .onClick((): void => { this.handleMergeInto(other); })
              }, (other: SessionSpeakerItem): string => other.id)
            }.width('100%')
          }.width('100%')
        }
      }.width('100%').padding({ left: 20, right: 20, top: 4, bottom: 28 })
    }.width('100%')
  }
}
