import type { Profile } from '../engine/schema/profile';
import { reviewInstall, type ReviewInstallRow } from '../engine/applications/review';
import { ENGINE_RELEASE, RELEASE_PRINCIPAL, releaseLinks } from '../engine/release';
import { h } from './dom';
import { icon } from './icons';

/**
 * Review Install (src/engine/applications/review.ts): what the deployment will install, before the
 * package is generated. Three kinds of information are kept apart: planned (this website), known
 * only on the target computer, and confirmed during the deployment (the installation report).
 */

const UNATTENDED: Record<ReviewInstallRow['unattended'], [string, string]> = {
  yes: ['Unattended', 'ok'],
  'may prompt': ['May prompt', 'warn'],
  no: ['Needs a person', 'warn'],
  unknown: ['Unattended (not confirmed)', 'info'],
};

function details(r: ReviewInstallRow): HTMLElement {
  const dl = h('dl', { class: 'ri-details' });
  const add = (term: string, ...value: (Node | string)[]) => dl.append(h('dt', {}, term), h('dd', {}, ...value));
  add('WinGet ID', h('code', {}, r.packageIdentifier));
  add('Source', r.sourceLabel);
  if (r.publisher) add('Publisher', r.publisher);
  add('Version', r.versionConstraint);
  if (r.catalogVersion) add('Last seen in winget-pkgs', `${r.catalogVersion.version} (checked ${r.catalogVersion.checkedAt}; WinGet may offer a newer one)`);
  add('Scope', r.scope);
  add('Installed with', r.installedWith);
  add('Installer', h('span', { class: 'ri-target' }, 'URL, file name and SHA-256 are resolved on the target computer by WinGet from the package manifest. This website has not downloaded or checked the installer.'));
  add('Verification', h('ul', { class: 'ri-plain' }, ...r.verification.map((v) => h('li', {}, v))));
  if (r.limitations.length) add('Limitations', h('ul', { class: 'ri-plain' }, ...r.limitations.map((v) => h('li', {}, v))));
  add('Selected by', r.selectedBy.join(', '));
  return dl;
}

/** The Review Install card (Deployment package page and Quick Deployment's final review). */
export function reviewInstallCard(p: Profile, opts: { testId?: string } = {}): HTMLElement {
  const ri = reviewInstall(p);
  const list = h(
    'ol',
    { class: 'ri-list', 'data-testid': 'review-install-list' },
    ...ri.rows.map((r) => {
      const [label, tone] = UNATTENDED[r.unattended];
      return h(
        'li',
        { 'data-key': r.key },
        h(
          'details',
          {},
          h(
            'summary',
            {},
            h('span', { class: 'ri-name' }, r.name),
            h('span', { class: 'ri-meta' }, [r.publisher, r.source, r.packageIdentifier, r.versionConstraint.startsWith('exactly') ? r.versionConstraint : 'latest'].filter(Boolean).join(' · ')),
            h('span', { class: `badge ${tone}` }, label),
          ),
          details(r),
        ),
      );
    }),
  );
  return h(
    'section',
    { class: 'card review-install', ...(opts.testId ? {} : { id: 'review-install' }), 'data-testid': opts.testId ?? 'review-install' },
    h('div', { class: 'card-head' }, h('div', { class: 'card-title' }, icon('list'), h('h3', {}, 'Review Install')), h('p', { class: 'card-desc' }, `${ri.counts.total} application${ri.counts.total === 1 ? '' : 's'} will be installed, after resolving the profiles, your additions and removals, and duplicates. Open an application to see its exact WinGet identity.`)),
    h(
      'div',
      { class: 'ri-legend', 'data-testid': 'review-install-legend' },
      h('p', {}, h('strong', {}, 'Planned here: '), 'which packages, from which source, which version constraint, how each is verified.'),
      h('p', {}, h('strong', {}, 'Known only on the target computer: '), ...ri.knownOnTarget.slice(0, 3).map((t) => `${t} `)),
      h('p', {}, h('strong', {}, 'Confirmed during the deployment: '), ri.knownOnTarget[3]!),
    ),
    ri.rows.length ? list : h('p', { class: 'desc' }, 'No applications are selected.'),
    ri.manual.length ? h('div', { class: 'ri-manual' }, h('h4', {}, 'Not installed automatically (a person installs these)'), h('ul', { class: 'ri-plain' }, ...ri.manual.map((m) => h('li', {}, h('strong', {}, `${m.name}: `), m.reason)))) : null,
  );
}

/** The signed engine release this website builds deployments with, with links that never change. */
export function engineReleaseCard(): HTMLElement {
  const m = ENGINE_RELEASE;
  const links = releaseLinks(m);
  const a = (href: string, text: string) => h('a', { href, target: '_blank', rel: 'noopener noreferrer' }, text);
  return h(
    'section',
    { class: 'card engine-release', 'data-testid': 'engine-release' },
    h('div', { class: 'card-head' }, h('div', { class: 'card-title' }, icon('shield'), h('h3', {}, 'Signed application engine')), h('p', { class: 'card-desc' }, 'The PowerShell code that installs the applications is the same for every deployment and published as a signed release. What you selected is data, never generated code.')),
    h(
      'dl',
      { class: 'ri-details' },
      h('dt', {}, 'Engine'), h('dd', {}, `${m.version} (release ${m.releaseTag})`),
      h('dt', {}, 'Source code'), h('dd', {}, a(links.source, `commit ${m.sourceCommit.slice(0, 12)}`)),
      h('dt', {}, 'Signed by'), h('dd', {}, `${RELEASE_PRINCIPAL}, Ed25519 key `, h('code', { 'data-testid': 'engine-key-fingerprint' }, m.signer.keyFingerprint)),
      h('dt', {}, 'Release'), h('dd', {}, a(links.release, m.releaseTag), ' · ', a(links.publicKey, 'public key at the release tag'), ' · ', a(links.verifyGuide, 'how to verify')),
    ),
    h('p', { class: 'desc' }, "Before the engine starts, the deployment checks the release signature with Windows' own ssh-keygen and every engine file against the signed SHA-256 values; an engine that fails is never run. That check uses the key inside the package, so it catches a damaged engine or one from another release, not a package someone changed deliberately. To rule that out, check the package with the key published on GitHub (WindowsDeployment\\release\\VERIFY.txt, how to verify)."),
  );
}
