export default {
  extends: ['@commitlint/config-conventional'],
  // commitlint's own ignores pass any title starting "revert ", "fixup!" or "Merge": only the
  // title of GitHub's Revert button, whose release counts as a fix
  defaultIgnores: false,
  ignores: [(message) => /^Revert "[^\n]+"(\n|$)/.test(message)],
  plugins: [{
    rules: {
      // "&" for "and" in a title, never "+"
      'header-no-plus': ({header}) => [!/(^|\s)\+(\s|$)/.test(header ?? ''), 'use "&", not "+"'],
    },
  }],
  rules: {
    'type-enum': [2, 'always', [
      'feat', 'fix', 'docs', 'style', 'refactor', 'perf', 'test', 'build', 'ci', 'chore', 'revert',
    ]],
    'type-case': [2, 'always', 'lower-case'],
    'type-empty': [2, 'never'],
    'subject-empty': [2, 'never'],
    'subject-full-stop': [2, 'never', '.'],
    // off: acronyms such as VM, TPM and DHCP fail every case rule
    'subject-case': [0],
    'header-max-length': [2, 'always', 100],
    'header-no-plus': [2, 'always'],
    'body-max-line-length': [2, 'always', 200],
    'footer-max-line-length': [2, 'always', 200],
  },
};
