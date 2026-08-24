export enum TerminalSessionStatus {
  ACTIVE = 'active',
  IDLE = 'idle'
}

export class TerminalLine {
  text: string;
  tone: string;

  constructor(text: string, tone: string = 'output') {
    this.text = text;
    this.tone = tone;
  }
}

export class TerminalSession {
  id: string;
  title: string;
  shell: string;
  location: string;
  status: TerminalSessionStatus;
  lines: TerminalLine[];

  constructor(id: string, title: string, shell: string, location: string, lines: TerminalLine[]) {
    this.id = id;
    this.title = title;
    this.shell = shell;
    this.location = location;
    this.status = TerminalSessionStatus.ACTIVE;
    this.lines = lines;
  }
}
