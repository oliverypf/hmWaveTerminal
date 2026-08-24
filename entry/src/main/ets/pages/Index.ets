import { TerminalLine, TerminalSession } from '../models/TerminalModels';
import { PtyTerminalBackend } from '../services/PtyTerminalBackend';
import { pasteboard } from '@kit.BasicServicesKit';

const backend: PtyTerminalBackend = new PtyTerminalBackend();

@Component
struct SessionRail {
  @Prop sessions: TerminalSession[];
  @Link activeId: string;
  @BuilderParam onAdd: () => void;

  build() {
    Column() {
      Row() {
        Text('SESSIONS')
          .fontSize(11)
          .fontWeight(FontWeight.Bold)
          .fontColor('#7D8795')
          .layoutWeight(1)
        Button('+')
          .fontSize(20)
          .fontColor('#AAB4C2')
          .backgroundColor('#202832')
          .width(34)
          .height(30)
          .onClick(() => this.onAdd())
      }
      .width('100%')
      .height(44)
      .padding({ left: 18, right: 12 })

      Divider().color('#29323D').strokeWidth(1)

      ForEach(this.sessions, (session: TerminalSession) => {
        Row() {
          Circle({ width: 7, height: 7 })
            .fill(session.id === this.activeId ? '#55D38A' : '#667180')
            .margin({ right: 11 })
          Column() {
            Text(session.title)
              .fontSize(13)
              .fontColor(session.id === this.activeId ? '#F2F5F8' : '#AAB4C2')
              .maxLines(1)
            Text(session.location)
              .fontSize(11)
              .fontColor('#687382')
              .margin({ top: 3 })
          }
          .alignItems(HorizontalAlign.Start)
        }
        .width('100%')
        .height(58)
        .padding({ left: 18, right: 10 })
        .backgroundColor(session.id === this.activeId ? '#202A35' : '#151B22')
        .onClick(() => this.activeId = session.id)
      }, (session: TerminalSession) => session.id)

      Blank()
      Text('BACKEND')
        .fontSize(10)
        .fontColor('#667180')
        .margin({ bottom: 7 })
      Text(backend.isDegraded() ? 'IN-MEMORY / FALLBACK' : 'NATIVE PTY / LOCAL')
        .fontSize(10)
        .fontColor('#55D38A')
        .margin({ bottom: 20 })
    }
    .width(224)
    .height('100%')
    .backgroundColor('#151B22')
    .alignItems(HorizontalAlign.Start)
  }
}

@Component
struct TerminalPane {
  @Prop session: TerminalSession;
  @Link activeId: string;
  // 窗格可能因 ForEach 键值变化被重建：输入内容提升到 Index 的 Map 中，
  // 重建时通过 initialInput 恢复初值，onChange 时同步回 Index，避免文字丢失
  @Prop initialInput: string = '';
  @State inputText: string = '';
  onCommand: (sessionId: string, command: string) => void = (sessionId: string, command: string): void => {};
  onClose: (sessionId: string) => void = (sessionId: string): void => {};
  onInputChanged: (sessionId: string, text: string) => void = (sessionId: string, text: string): void => {};

  aboutToAppear(): void {
    this.inputText = this.initialInput;
  }

  private submitInput(): void {
    let command: string = this.inputText;
    if (command.trim().length === 0) {
      return;
    }
    this.onCommand(this.session.id, command);
    this.inputText = '';
    this.onInputChanged(this.session.id, '');
  }

  build() {
    Column() {
      Row() {
        Circle({ width: 7, height: 7 }).fill('#55D38A').margin({ right: 9 })
        Text(this.session.title)
          .fontSize(12)
          .fontColor('#D9E0E8')
          .layoutWeight(1)
        Text(this.session.shell)
          .fontSize(11)
          .fontColor('#748091')
          .margin({ right: 12 })
        Text('×')
          .fontSize(16)
          .fontColor('#8793A2')
          .padding({ left: 4, right: 4 })
          .onClick(() => this.onClose(this.session.id))
      }
      .height(38)
      .width('100%')
      .padding({ left: 14, right: 14 })
      .backgroundColor('#1D2630')

      Scroll() {
        Column() {
          ForEach(this.session.lines, (terminalLine: TerminalLine, lineIndex: number) => {
            Text(terminalLine.text)
              .fontSize(13)
              .fontFamily('monospace')
              .fontColor(terminalLine.tone === 'command' ? '#8CC8FF' : terminalLine.tone === 'muted' ? '#697585' : '#C7D0DA')
              .width('100%')
              .margin({ bottom: 7 })
          }, (terminalLine: TerminalLine, lineIndex: number) => this.session.id + '-line-' + lineIndex.toString())
          Blank()
        }
        .width('100%')
        .padding(14)
        .alignItems(HorizontalAlign.Start)
      }
      .width('100%')
      .layoutWeight(1)
      .scrollable(ScrollDirection.Vertical)
      .scrollBar(BarState.Auto)
      .backgroundColor('#0F141A')

      // 每个终端窗格拥有独立输入区（对齐 Wave Terminal 的 per-block input 设计）
      Row() {
        Text('⌘')
          .fontSize(13)
          .fontColor('#55D38A')
          .margin({ left: 12, right: 8 })
        TextInput({ text: this.inputText, placeholder: 'Run a command in ' + this.session.id })
          .fontSize(12)
          .fontColor('#D9E0E8')
          .placeholderColor('#687382')
          .backgroundColor('#151B22')
          .layoutWeight(1)
          .height(32)
          .enterKeyType(EnterKeyType.Done)
          .onChange((value: string) => {
            this.inputText = value;
            this.onInputChanged(this.session.id, value);
          })
          .onSubmit(() => {
            this.submitInput();
          })
        Text('↵')
          .fontSize(13)
          .fontColor('#667180')
          .padding({ left: 10, right: 12, top: 8, bottom: 8 })
          .onClick(() => {
            this.submitInput();
          })
      }
      .width('100%')
      .height(44)
      .backgroundColor('#161E27')
    }
    .width('100%')
    .height('100%')
    .border({ width: this.activeId === this.session.id ? 1 : 0, color: '#4C9AFF' })
    .onClick(() => this.activeId = this.session.id)
  }
}

@Entry
@Component
struct Index {
  @State sessions: TerminalSession[] = [];
  @State activeId: string = 'local-1';
  @State layoutMode: string = 'grid';
  @State workAreaH: number = 0;

  private lastRefreshTime: number = 0;
  private refreshScheduled: boolean = false;
  // 会话输入框文字（sessionId → text），窗格重建后恢复
  private inputMap: Map<string, string> = new Map<string, string>();
  @State lastEvent: string = 'init';
  // 复制反馈提示：点击诊断条复制成功后短暂显示
  @State copyTip: string = '';

  aboutToAppear(): void {
    this.refreshSessions();
    // native 输出异步到达时刷新会话列表，节流约 100ms 避免高频重建 UI
    backend.onSessionsChanged((): void => {
      let now: number = Date.now();
      let elapsed: number = now - this.lastRefreshTime;
      if (elapsed < 100) {
        // 节流窗口内不丢弃通知，安排尾沿延迟刷新（否则 shell 输出会永久丢失）
        if (!this.refreshScheduled) {
          this.refreshScheduled = true;
          setTimeout((): void => {
            this.refreshScheduled = false;
            this.lastRefreshTime = Date.now();
            this.refreshSessions();
          }, 100 - elapsed);
        }
        return;
      }
      this.lastRefreshTime = now;
      this.refreshSessions();
    });
    // 首屏自动建会话：避免真实 PTY 后端无预置会话导致空白页（降级时也有 mock 会话）
    if (this.sessions.length === 0) {
      this.addSession();
    }
  }

  private refreshSessions(): void {
    this.sessions = backend.listSessions();
    // 同步诊断条事件（后端在各关键节点更新 lastEvent）
    this.lastEvent = backend.getLastEvent();
  }

  private inputFor(sessionId: string): string {
    let value: string | undefined = this.inputMap.get(sessionId);
    return value === undefined ? '' : value;
  }

  private backendMode(): string {
    if (backend.isDegraded()) {
      return 'FALLBACK';
    }
    return backend.isLoaded() ? 'NATIVE PTY' : 'LOADING';
  }

  private activeLineCount(): number {
    let active: TerminalSession | undefined =
      this.sessions.find((s: TerminalSession): boolean => s.id === this.activeId);
    return active === undefined ? 0 : active.lines.length;
  }

  // 诊断条完整文本（同时用于显示与单击复制）
  private diagLine(): string {
    return 'DIAG v5 mode=' + this.backendMode() +
      (backend.isDegraded() ? '(' + backend.getDegradedReason() + ')' : '') +
      '  so=' + backend.getNativeInfo() +
      '  active=' + this.activeId +
      '  lines=' + this.activeLineCount().toString() +
      '  lastEvent=' + this.lastEvent;
  }

  // 单击复制整条诊断文本到剪贴板，并短暂提示
  private copyDiagLine(): void {
    try {
      let data = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, this.diagLine());
      let sysPaste = pasteboard.getSystemPasteboard();
      sysPaste.setData(data);
      this.copyTip = 'COPIED';
      setTimeout((): void => {
        this.copyTip = '';
      }, 1500);
    } catch (err) {
      console.error('Index copyDiagLine error: ' + JSON.stringify(err));
    }
  }

  private async submitCommand(sessionId: string, command: string): Promise<void> {
    console.info('[Index] submitCommand enter sid=' + sessionId + ' cmd=' + command);
    try {
      await backend.write(sessionId, command);
      console.info('[Index] backend.write done sid=' + sessionId);
      this.refreshSessions();
    } catch (err) {
      console.error('Index submitCommand error: ' + JSON.stringify(err));
    }
  }

  // 把会话按布局切成行：
  // single(单窗) = 只显示当前选中的会话，与左侧 session 选择一一对应；
  // grid(网格) = 每行 2 个平铺全部会话，超出可视区域纵向滚动
  private sessionRows(): TerminalSession[][] {
    if (this.layoutMode === 'single') {
      let active: TerminalSession | undefined = this.sessions.find((s: TerminalSession): boolean => s.id === this.activeId);
      return active === undefined ? [] : [[active]];
    }
    let size: number = 2;
    let rows: TerminalSession[][] = [];
    for (let i = 0; i < this.sessions.length; i += size) {
      rows.push(this.sessions.slice(i, i + size));
    }
    return rows;
  }

  private async addSession(): Promise<void> {
    try {
      let session: TerminalSession = await backend.createSession();
      this.sessions = backend.listSessions();
      if (session.id !== '') {
        this.activeId = session.id;
      }
    } catch (err) {
      console.error('Index addSession error: ' + JSON.stringify(err));
    }
  }

  private async closeSession(sessionId: string): Promise<void> {
    try {
      await backend.closeSession(sessionId);
      this.sessions = backend.listSessions();
      this.inputMap.delete(sessionId);
      if (this.activeId === sessionId && this.sessions.length > 0) {
        this.activeId = this.sessions[0].id;
      }
    } catch (err) {
      console.error('Index closeSession error: ' + JSON.stringify(err));
    }
  }

  // 窗格高度自适应：按当前会话数均分工作区高度（少则大、多则缩小后滚动）
  private paneHeight(): number {
    let count: number = this.sessions.length;
    if (count === 0) {
      return 320;
    }
    if (this.layoutMode === 'single') {
      return this.workAreaH > 0 ? this.workAreaH - 20 : 560;
    }
    let rows: number = Math.ceil(count / 2);
    if (this.workAreaH > 0) {
      let h: number = (this.workAreaH - 20 - (rows - 1) * 10) / rows;
      return Math.max(230, h);
    }
    return 320;
  }

  build() {
    Row() {
      SessionRail({
        sessions: this.sessions,
        activeId: $activeId,
        onAdd: (): void => {
          this.addSession();
        }
      })

      Column() {
        Row() {
          Column() {
            Text('Terminal workspace · v5')
              .fontSize(20)
              .fontWeight(FontWeight.Bold)
              .fontColor('#F2F5F8')
            Text('LOCAL DEVELOPMENT  /  ' + this.sessions.length.toString() + ' SESSIONS')
              .fontSize(10)
              .fontColor('#748091')
              .margin({ top: 5 })
          }
          .alignItems(HorizontalAlign.Start)
          .layoutWeight(1)

          Text('●  CONNECTED')
            .fontSize(11)
            .fontColor('#55D38A')
            .margin({ right: 24 })
          Button('单窗')
            .fontSize(12)
            .fontColor(this.layoutMode === 'single' ? '#FFFFFF' : '#8793A2')
            .backgroundColor(this.layoutMode === 'single' ? '#315C8C' : '#202832')
            .width(52)
            .height(30)
            .onClick(() => this.layoutMode = 'single')
          Button('2 × 2')
            .fontSize(12)
            .fontColor(this.layoutMode === 'grid' ? '#FFFFFF' : '#8793A2')
            .backgroundColor(this.layoutMode === 'grid' ? '#315C8C' : '#202832')
            .width(58)
            .height(30)
            .margin({ left: 6 })
            .onClick(() => this.layoutMode = 'grid')

          Button('+ 新建终端')
            .fontSize(12)
            .fontColor('#FFFFFF')
            .backgroundColor('#2E7D5B')
            .width(96)
            .height(30)
            .margin({ left: 16 })
            .onClick((): void => {
              this.addSession();
            })
        }
        .height(74)
        .width('100%')
        .padding({ left: 24, right: 24 })
        .backgroundColor('#19212A')

        // 屏幕诊断条：无需 hilog 即可判断链路断点（模式/降级原因/选中会话/行数/最近事件）
        // 单击即可复制整行到剪贴板，长按也可选中复制
        Text(this.diagLine() + (this.copyTip.length > 0 ? '   [' + this.copyTip + ']' : ''))
          .fontSize(10)
          .fontFamily('monospace')
          .fontColor('#7D8896')
          .width('100%')
          .padding({ left: 24, right: 24, top: 4, bottom: 4 })
          .backgroundColor('#121A22')
          .copyOption(CopyOptions.LocalDevice)
          .onClick(() => {
            this.copyDiagLine();
          })

        Scroll() {
          Column() {
            ForEach(this.sessionRows(), (row: TerminalSession[], rowIndex: number) => {
              Row() {
                ForEach(row, (session: TerminalSession) => {
                  TerminalPane({
                    session: session,
                    activeId: $activeId,
                    initialInput: this.inputFor(session.id),
                    onCommand: (sessionId: string, command: string): void => {
                      // fire-and-forget：submitCommand 内部自行 await + 兑底
                      this.submitCommand(sessionId, command);
                    },
                    onClose: (sessionId: string): void => {
                      // fire-and-forget：closeSession 内部自行 await + 兑底
                      this.closeSession(sessionId);
                    },
                    onInputChanged: (sessionId: string, text: string): void => {
                      this.inputMap.set(sessionId, text);
                    }
                  })
                  .layoutWeight(1)
                  .height(this.paneHeight())
                  .margin({ left: 5, right: 5 })
                }, (session: TerminalSession) => session.id + '-' + session.lines.length.toString())
              }
              .width('100%')
              .margin({ bottom: 10 })
            }, (row: TerminalSession[], rowIndex: number) => this.layoutMode + '-' + rowIndex + '-' + row.length)
          }
          .width('100%')
          .padding(10)
        }
        .width('100%')
        .layoutWeight(1)
        .scrollable(ScrollDirection.Vertical)
        .scrollBar(BarState.Auto)
        .align(Alignment.Top)
        .backgroundColor('#0B1015')
        .onAreaChange((oldVal: Area, newVal: Area) => {
          this.workAreaH = Number(newVal.height);
        })
      }
      .layoutWeight(1)
      .height('100%')
      .backgroundColor('#0B1015')
    }
    .width('100%')
    .height('100%')
    .backgroundColor('#0B1015')
  }
}
