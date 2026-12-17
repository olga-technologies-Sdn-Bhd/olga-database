-- OLGA member-facing vocabulary for an already-provisioned Dev database.
-- Run the entire file as the Dev migration identity. A second run makes no changes.
-- Exact prior values protect locally edited wording. Codes and answers stay intact.
BEGIN;

DO $dev_database$
BEGIN
    IF current_database() <> 'olga_connect_dev' THEN
        RAISE EXCEPTION 'This vocabulary update targets olga_connect_dev; connected to %.', current_database();
    END IF;
END;
$dev_database$;

SELECT pg_advisory_xact_lock(hashtextextended('olga_schema_migration', 0));
SET LOCAL ROLE olga_ddl_admin;

WITH sector_copy(sector_code, old_name, new_name) AS (VALUES
    ('TECHNOLOGY', 'Technology, Software & AI', 'Technology, software & AI'),
    ('FINANCIAL_SERVICES', 'Financial Services, Fintech & Insurance', 'Financial services, fintech & insurance'),
    ('HEALTHCARE', 'Healthcare & Life Sciences', 'Healthcare & life sciences'),
    ('EDUCATION', 'Education & Training', 'Education & training'),
    ('GOVERNMENT', 'Government & Public Sector', 'Government & public sector'),
    ('MANUFACTURING', 'Manufacturing & Industrial', 'Manufacturing & industry'),
    ('RETAIL', 'Retail, Consumer Goods & E-commerce', 'Retail, consumer goods & e-commerce'),
    ('MEDIA', 'Media, Marketing & Creative', 'Media, marketing & creative'),
    ('ENERGY', 'Energy, Utilities & Climate', 'Energy, utilities & climate'),
    ('CONSTRUCTION', 'Construction, Real Estate & Infrastructure', 'Construction, real estate & infrastructure'),
    ('LOGISTICS', 'Logistics, Supply Chain & Mobility', 'Logistics, supply chain & mobility'),
    ('PROFESSIONAL_SERVICES', 'Professional & Business Services', 'Professional & business services'),
    ('AGRICULTURE', 'Agriculture & Food', 'Agriculture & food'),
    ('TRAVEL', 'Travel, Hospitality & Events', 'Travel, hospitality & events'),
    ('NONPROFIT', 'Nonprofit & Social Impact', 'Nonprofit & social impact'),
    ('OTHER', 'Other / Not listed', 'Other (not listed)')
),
prompt_copy(question_api_id, old_prompt, new_prompt) AS (VALUES
    ('q_organization_provides_v1', 'What does your organization primarily provide?', 'What does your organization mainly provide?'),
    ('q_customer_segments_v1', 'Who do you primarily serve?', 'Who do you mainly serve?'),
    ('q_markets_v1', 'Which markets do you operate in or want to enter?', 'Which markets do you work in or want to enter?'),
    ('q_technology_buyer_v1', 'Who normally buys or uses your solution?', 'Who usually buys or uses your product or service?'),
    ('q_technology_stage_v1', 'What stage is the product or business?', 'What stage is your product or business at?'),
    ('q_finance_segment_v1', 'Which financial-services segment best describes your work?', 'Which area of financial services best describes your work?'),
    ('q_finance_model_v1', 'What is your operating model?', 'How does your business operate?'),
    ('q_finance_seeking_v1', 'What type of partnership are you seeking?', 'What kind of partnership are you looking for?'),
    ('q_healthcare_seeking_v1', 'What type of collaboration are you seeking?', 'What kind of collaboration are you looking for?'),
    ('q_education_segment_v1', 'Which education segment do you serve?', 'Which area of education do you serve?'),
    ('q_education_delivery_v1', 'How is the education or training delivered?', 'How do you deliver education or training?'),
    ('q_government_area_v1', 'Which public-service or policy areas are relevant to your work?', 'Which public service or policy areas apply to your work?'),
    ('q_government_role_v1', 'What best describes your current public-sector role?', 'What best describes your role in the public sector?'),
    ('q_government_seeking_v1', 'What external support or collaboration is relevant?', 'What outside support or collaboration are you looking for?'),
    ('q_manufacturing_capability_v1', 'Which capabilities do you provide?', 'What manufacturing services or capabilities do you offer?'),
    ('q_manufacturing_seeking_v1', 'What are you currently seeking?', 'What are you looking for?'),
    ('q_retail_category_v1', 'Which product categories are relevant?', 'Which product categories apply to your work?'),
    ('q_retail_seeking_v1', 'What type of partner are you seeking?', 'What kind of partner are you looking for?'),
    ('q_telecom_area_v1', 'Which telecommunications area best describes your work?', 'Which area of telecommunications best describes your work?'),
    ('q_telecom_customer_v1', 'Which customer segments do you serve?', 'Which types of customers do you serve?'),
    ('q_telecom_seeking_v1', 'What type of partnership is relevant?', 'What kind of partnership are you looking for?'),
    ('q_media_capability_v1', 'Which capabilities do you provide?', 'What media or creative services do you offer?'),
    ('q_media_platform_v1', 'Which audiences or platforms are most relevant?', 'Which audiences or platforms apply to your work?'),
    ('q_media_seeking_v1', 'What type of collaboration are you seeking?', 'What kind of collaboration are you looking for?'),
    ('q_energy_stage_v1', 'What project stage do you support?', 'Which stages of a project do you support?'),
    ('q_energy_seeking_v1', 'What are you seeking?', 'What are you looking for?'),
    ('q_construction_asset_v1', 'Which asset classes are relevant?', 'Which types of property or infrastructure apply to your work?'),
    ('q_construction_role_v1', 'What is your role in the project lifecycle?', 'What role do you play in projects?'),
    ('q_construction_seeking_v1', 'What are you seeking?', 'What are you looking for?'),
    ('q_logistics_mode_v1', 'Which transport modes do you support?', 'Which types of transport do you support?'),
    ('q_logistics_seeking_v1', 'What are you currently seeking?', 'What are you looking for?'),
    ('q_professional_discipline_v1', 'Which professional discipline best describes your work?', 'Which professional field best describes your work?'),
    ('q_professional_client_v1', 'Which types of clients do you primarily serve?', 'Which types of clients do you mainly serve?'),
    ('q_professional_seeking_v1', 'What type of opportunities are relevant?', 'What kind of opportunities are you looking for?'),
    ('q_agriculture_category_v1', 'Which product categories are relevant?', 'Which product categories apply to your work?'),
    ('q_agriculture_seeking_v1', 'What are you currently seeking?', 'What are you looking for?'),
    ('q_travel_segment_v1', 'Which segment best describes your work?', 'Which area of travel, hospitality or events best describes your work?'),
    ('q_travel_customer_v1', 'Which customer groups do you serve?', 'Which types of customers do you serve?'),
    ('q_travel_seeking_v1', 'What type of partnership are you seeking?', 'What kind of partnership are you looking for?'),
    ('q_nonprofit_cause_v1', 'Which cause areas are relevant?', 'Which causes do you work on?'),
    ('q_nonprofit_model_v1', 'What is your operating model?', 'How does your organization operate?'),
    ('q_nonprofit_seeking_v1', 'What type of support are you seeking?', 'What kind of support are you looking for?'),
    ('q_other_counterpart_v1', 'What type of people or organizations would be useful to meet?', 'What kinds of people or organizations would you like to meet?')
),
option_copy(question_api_id, option_code, old_label, new_label) AS (VALUES
    ('q_offers_v1', 'ADVISORY', 'Mentoring or advisory', 'Mentoring or advice'),
    ('q_technology_product_v1', 'AI_ML', 'AI / ML', 'AI and machine learning'),
    ('q_technology_product_v1', 'CONSUMER_APP', 'Consumer application', 'Consumer app'),
    ('q_technology_buyer_v1', 'SMES', 'SMEs', 'Small and medium businesses'),
    ('q_finance_segment_v1', 'REGTECH', 'Regtech', 'Regulatory technology'),
    ('q_healthcare_area_v1', 'PHARMA', 'Pharmaceutical', 'Pharmaceuticals'),
    ('q_retail_channel_v1', 'PHYSICAL', 'Physical retail', 'Physical stores'),
    ('q_telecom_customer_v1', 'SMES', 'SMEs', 'Small and medium businesses'),
    ('q_media_platform_v1', 'B2B', 'B2B', 'Business audiences'),
    ('q_professional_discipline_v1', 'HR', 'HR', 'Human resources'),
    ('q_professional_client_v1', 'SMES', 'SMEs', 'Small and medium businesses')
),
updated_sectors AS (
    UPDATE core.sector AS s
    SET name = copy.new_name, updated_at = CURRENT_TIMESTAMP
    FROM sector_copy AS copy
    WHERE s.sector_code = copy.sector_code
      AND s.status = 'ACTIVE'
      AND s.name = copy.old_name
    RETURNING s.sector_code
),
question_copy AS (
    SELECT q.question_api_id,
           q.prompt AS old_prompt,
           q.configuration_json AS old_configuration,
           COALESCE(p.new_prompt, q.prompt) AS new_prompt,
           CASE WHEN options.relabelled
                THEN jsonb_set(q.configuration_json, '{options}', options.value, false)
                ELSE q.configuration_json END AS new_configuration
    FROM core.profile_question AS q
    LEFT JOIN prompt_copy AS p
        ON p.question_api_id = q.question_api_id AND p.old_prompt = q.prompt
    LEFT JOIN LATERAL (
        SELECT jsonb_agg(
                   CASE WHEN o.new_label IS NOT NULL THEN jsonb_set(entry.value, '{label}', to_jsonb(o.new_label), false)
                        ELSE entry.value END
                   ORDER BY entry.ordinality
               ) AS value,
               bool_or(o.new_label IS NOT NULL) AS relabelled
        FROM jsonb_array_elements(
            CASE WHEN jsonb_typeof(q.configuration_json->'options') = 'array'
                 THEN q.configuration_json->'options' ELSE '[]'::jsonb END
        ) WITH ORDINALITY AS entry(value, ordinality)
        LEFT JOIN option_copy AS o
            ON o.question_api_id = q.question_api_id
           AND o.option_code = entry.value->>'code'
           AND o.old_label = entry.value->>'label'
    ) AS options ON true
    WHERE q.status = 'ACTIVE'
      AND q.question_version = 1
      AND (p.new_prompt IS NOT NULL OR options.relabelled)
),
updated_questions AS (
    UPDATE core.profile_question AS q
    SET prompt = copy.new_prompt, configuration_json = copy.new_configuration, updated_at = CURRENT_TIMESTAMP
    FROM question_copy AS copy
    WHERE q.question_api_id = copy.question_api_id
      AND q.status = 'ACTIVE'
      AND q.question_version = 1
      AND q.prompt = copy.old_prompt
      AND q.configuration_json = copy.old_configuration
    RETURNING q.question_api_id
)
SELECT (SELECT count(*) FROM updated_sectors) AS sector_labels_updated,
       (SELECT count(*) FROM updated_questions) AS question_rows_updated;

COMMIT;
