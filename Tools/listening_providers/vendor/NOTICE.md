Serving code sources (no weights):

- qev: OmniJev/OneJev revision 81ce62f1597c91e46767d4d02d6ac2e18534fe94, Apache-2.0, qev serving files only, plus baselabs/joey-1 serve.patch at 9efbe485efbed9598dfca5294cbbe8da00e21908. No training code or setup.sh is executed. Joey uses slot_lm, so no pickle readout head is needed.
- clef_release.py: Cloudflare/clef-flash joint_schema_model.py at fb4417d31c1d0f9e7e77f1141b40aaede7491e00, Apache-2.0. Kept unchanged.

See adjacent license files. Changes to vendor code must update manifest.json source hashes.
