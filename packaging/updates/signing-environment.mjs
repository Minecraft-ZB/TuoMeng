// Apply the same transport normalization to every signing field. Do not
// trim spaces inside credentials or pass multiline input to workflow files.
export function signingEnvironment(env) {
  const values = {};
  for (const name of ['STORE_PASSWORD', 'KEY_ALIAS', 'KEY_PASSWORD']) {
    const value = (env['SIGNING_' + name] ?? '').replace(/^\uFEFF/, '').replace(/\r?\n$/, '');
    if (!value || /[\r\n\0]/.test(value)) {
      throw new Error('Invalid or missing Android signing field: ' + name);
    }
    values['TUOMENG_ANDROID_' + name] = value;
  }
  return values;
}
