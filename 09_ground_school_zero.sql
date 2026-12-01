-- 09: Rename the onboarding step to Ground School Zero (1 Dec 2026). Key stays 'preflight_academy' so existing progress is kept.
update public.step_templates set
 title='Complete SAC Ground School Zero (free online ground school)',
 help='Our free online course for aspiring pilots: read the 10 modules, pass the quizzes and get your certificate. A must-do before you go further. [Open Ground School Zero](https://learn.sudishaviation.com.np/)',
 fields='[{"k": "read", "l": "I have completed Ground School Zero", "t": "check"}]'::jsonb
 where key='preflight_academy';
