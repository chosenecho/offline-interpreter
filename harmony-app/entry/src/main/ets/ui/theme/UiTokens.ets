export class UiTokens {
  static readonly touch: number = 44;
  static readonly row: number = 52;
  static readonly gutter: number = 16;
  static readonly inset: number = 20;
  static readonly radius: number = 20;
  static readonly body: number = 16;
  static readonly caption: number = 14;
  // TabSegmentButtonV2 defaults to 1 and supports scaling up to 2.
  static readonly segmentMaxScale: number = 2;
  static readonly pageWidth: number = 600;
  static readonly bottom: number = 32;
}

const speakerColors: Resource[] = [
  $r('app.color.speaker_0'), $r('app.color.speaker_1'), $r('app.color.speaker_2'),
  $r('app.color.speaker_3'), $r('app.color.speaker_4'), $r('app.color.speaker_5'),
];

export function speakerTint(index: number): Resource {
  return speakerColors[index % speakerColors.length] ?? speakerColors[0];
}
