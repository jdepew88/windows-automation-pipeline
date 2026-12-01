import { MEDIA_CREATION_TOOL_LINK, MEDIA_CREATION_TOOL_URL, USB_STEPS, usbCopyNotes, usbExistingNotes, usbLayout, usbVerifyParts, type UsbNames } from '../engine/usb';
import { h } from './dom';
import { icon } from './icons';

/**
 * "Prepare Your Windows Installation USB": the five steps, the WDB files on the drive and the notes,
 * from src/engine/usb.ts (the same text README.txt and INSTALLATION.txt carry). The section title
 * is rendered by the caller, so each page keeps its own heading level and anchor.
 */
export function usbInstructionsBody(n: UsbNames): HTMLElement[] {
  return [
    h(
      'a',
      { class: 'btn primary mct-link', href: MEDIA_CREATION_TOOL_URL, target: '_blank', rel: 'noopener noreferrer', 'data-testid': 'media-creation-tool-link' },
      icon('download'),
      h('span', { class: 'btn-label' }, MEDIA_CREATION_TOOL_LINK),
      icon('external'),
    ),
    h('ol', { class: 'howto usb-steps', 'data-testid': 'usb-steps' }, ...USB_STEPS.map((s) => h('li', {}, h('strong', {}, `${s.title} `), s.text))),
    h('h4', { class: 'usb-sub' }, 'WDB files added to the USB drive'),
    h('pre', { class: 'usb-layout', 'aria-label': 'WDB files on the USB drive', 'data-testid': 'usb-layout' }, usbLayout(n)),
    ...usbCopyNotes(n).map((t) => h('p', { class: 'desc' }, t)),
    h('div', { class: 'usb-existing', 'data-testid': 'usb-existing' }, icon('alert'), h('div', {}, ...usbExistingNotes(n).map((t) => h('p', {}, t)))),
    h('p', { class: 'desc usb-verify', 'data-testid': 'usb-verify' }, ...usbVerifyParts(n).map((t, i) => (i === 1 ? h('code', {}, t) : t))),
  ];
}
