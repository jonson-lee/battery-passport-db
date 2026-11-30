-- Only the selected comparison exposes its group number to the assessment FK.
-- Applying these DDL statements to existing rows also validates every assessment.
ALTER TABLE public.matchresult
    ADD COLUMN best_group_no bigint GENERATED ALWAYS AS (CASE WHEN is_best THEN group_no END) STORED,
    ADD CONSTRAINT matchresult_selected_group_key UNIQUE (test_id, best_group_no);

CREATE UNIQUE INDEX matchresult_one_best_per_test
    ON public.matchresult (test_id) WHERE is_best;

ALTER TABLE public.eligibility_assessment
    DROP CONSTRAINT eligibility_assessment_test_id_group_no_fkey,
    ADD CONSTRAINT eligibility_assessment_best_match_fk FOREIGN KEY (test_id, group_no)
        REFERENCES public.matchresult (test_id, best_group_no) DEFERRABLE INITIALLY IMMEDIATE;
